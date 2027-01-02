//! Session transcript 持久化。
//!
//! 设计：
//! - **布局**：`<state_root>/projects/<cwd_hash>/<session_id>/transcript.jsonl + meta.json`(状态根见 util/state_root.zig;默认 `~/.metacodes`)
//! - `cwd_hash`：cwd 的 xxhash64 → 16-char hex；同一项目目录的 session 聚在一起
//! - `session_id`：启动时生成（毫秒时间戳 hex + 4 byte 随机 hex），自然按时间排序
//! - **transcript.jsonl**：每 turn 结束时把 **新增** 的 message 追加成 JSONL
//!   - 每行一个 JSON：`{"role": "user|assistant", "blocks": [...]}`
//!   - blocks 数组里元素按类型序列化：
//!     - `{"type":"text","text":"..."}`
//!     - `{"type":"tool_use","id":"","name":"","input":"<json string>"}`
//!     - `{"type":"tool_result","tool_use_id":"","content":"...","is_error":bool}`
//!     - `{"type":"thinking","thinking":"..."}`
//!     - `{"type":"image","media_type":"image/png","data":"<base64>"}`
//!     - `{"type":"reasoning_item","model":"<model>","item":"<provider item JSON>"}`
//! - **meta.json**：每次写 transcript 后覆盖写入 {model, last_modified_ns, message_count, title_guess}
//! - **title_guess**：用户自己打的首段 user text 的前 80 字节（跳过宿主上下文与 host 注入；Skill 调用记作 `/名字 参数`）
//! - **加载**：逐行 parse JSONL 重建 Conversation；meta 用于 /resume 列表
//!
//! 写入先完成整条记录并循环处理 short write；JSONL regular file 仍不提供
//! power-loss framing，loader 必须把未完成尾部识别为未提交并报告。meta.json
//! 用临时文件 + renameReplace 原子替换。

const std = @import("std");
const json_depth = @import("metacodes-base").util.json_depth;
const pfs = @import("platform").fs;
const pdir = @import("platform").dir;
const ppaths = @import("platform").paths;
const platform_process = @import("platform").process;
const msg_mod = @import("metacodes-kernel").message;
const Conversation = @import("metacodes-kernel").conversation.Conversation;
const types = @import("metacodes-ai").types;
const extractImageResult = @import("metacodes-ai").json.extractImageResult;
const run_save = @import("run_save.zig");
const util_json = @import("metacodes-base").util.json;
const utf8 = @import("metacodes-base").util.utf8;
const util_fs = @import("metacodes-base").util.fs;
const util_time = @import("metacodes-base").util.time;
const file_lock = @import("metacodes-base").util.file_lock;
const session_lock = @import("session_lock.zig");
const session_handoff = @import("session_handoff.zig");
const content_id = @import("content_id.zig");
const context_blocks = @import("context_blocks.zig");
const host_injection_meter = @import("host_injection_meter.zig");
const run_journal = @import("metacodes-guard").core.tool_observation_journal;
const log = @import("metacodes-base").util.log;
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;
const version = @import("metacodes-base").version;
const sync = @import("platform").sync;

const session_id_mod = @import("metacodes-kernel").session_id;
pub const SessionId = session_id_mod.SessionId;
pub const ContentId = content_id.ContentId;
pub const StateRoot = @import("metacodes-base").util.state_root.StateRoot;

pub const FORMAT_VERSION: u32 = 1;
pub const DEFAULT_WRITER_PRODUCT: []const u8 = "metacodes";
pub const KERNEL_VERSION: []const u8 = version.semver;
pub const FOLDER_META_NAME: []const u8 = "folder.json";
pub const FOLDER_META_SCHEMA: []const u8 = "metacodes.project_folder.v1";
pub const MAX_FOLDER_META_BYTES: usize = 16 * 1024;
pub const MAX_METAWORK_WORKSPACE_SCAN: usize = 2000;

var folder_meta_tmp_seq: std.atomic.Value(u64) = .init(0);

pub const FormatInfo = struct {
    format_version: u32 = FORMAT_VERSION,
    writer_product: []const u8 = "",
    kernel_version: []const u8 = "",

    pub fn deinit(self: FormatInfo, allocator: std.mem.Allocator) void {
        if (self.writer_product.len > 0) allocator.free(self.writer_product);
        if (self.kernel_version.len > 0) allocator.free(self.kernel_version);
    }

    pub fn isFutureFormat(self: FormatInfo) bool {
        return self.format_version > FORMAT_VERSION;
    }
};

pub fn formatUnsupportedDiagnostic(allocator: std.mem.Allocator, info: FormatInfo) error{OutOfMemory}![]u8 {
    if (info.writer_product.len > 0 and info.kernel_version.len > 0) {
        return std.fmt.allocPrint(
            allocator,
            "saved session uses format_version {d}, newer than supported format_version {d} (written by {s} kernel {s}); upgrade to resume or modify it (read-only listing and viewing remain available)",
            .{ info.format_version, FORMAT_VERSION, info.writer_product, info.kernel_version },
        );
    }
    if (info.writer_product.len > 0) {
        return std.fmt.allocPrint(
            allocator,
            "saved session uses format_version {d}, newer than supported format_version {d} (written by {s}); upgrade to resume or modify it (read-only listing and viewing remain available)",
            .{ info.format_version, FORMAT_VERSION, info.writer_product },
        );
    }
    if (info.kernel_version.len > 0) {
        return std.fmt.allocPrint(
            allocator,
            "saved session uses format_version {d}, newer than supported format_version {d} (kernel {s}); upgrade to resume or modify it (read-only listing and viewing remain available)",
            .{ info.format_version, FORMAT_VERSION, info.kernel_version },
        );
    }
    return std.fmt.allocPrint(
        allocator,
        "saved session uses format_version {d}, newer than supported format_version {d}; upgrade to resume or modify it (read-only listing and viewing remain available)",
        .{ info.format_version, FORMAT_VERSION },
    );
}

pub fn transcriptTooLargeDiagnostic(allocator: std.mem.Allocator, session_dir: []const u8, byte_size: u64) error{OutOfMemory}![]u8 {
    const mib_whole = byte_size / (1024 * 1024);
    const mib_tenths = ((byte_size % (1024 * 1024)) * 10) / (1024 * 1024);
    const limit_mib = MAX_TRANSCRIPT_BYTES / (1024 * 1024);
    return std.fmt.allocPrint(
        allocator,
        "transcript at '{s}/transcript.jsonl' is {d}.{d} MiB, exceeding the {d} MiB load limit; back up and trim older lines from transcript.jsonl (keeping complete JSONL lines) or start a new session to recover",
        .{ session_dir, mib_whole, mib_tenths, limit_mib },
    );
}

fn logTranscriptTooLarge(session_dir: []const u8, byte_size: u64) void {
    const mib_whole = byte_size / (1024 * 1024);
    const mib_tenths = ((byte_size % (1024 * 1024)) * 10) / (1024 * 1024);
    const limit_mib = MAX_TRANSCRIPT_BYTES / (1024 * 1024);
    log.warn(
        "transcript",
        "transcript at '{s}/transcript.jsonl' is {d}.{d} MiB, exceeding the {d} MiB load limit; back up and trim older lines from transcript.jsonl (keeping complete JSONL lines) or start a new session to recover",
        .{ session_dir, mib_whole, mib_tenths, limit_mib },
    );
}

/// Recovery must remain bounded even when a hand-edited or corrupted session
/// contains an unbounded line. Normal sessions are far smaller; this is a
/// fail-closed parser limit, not a prompt/output limit.
const MAX_TRANSCRIPT_BYTES: usize = 128 * 1024 * 1024;
const MAX_TRANSCRIPT_LINE_BYTES: usize = MAX_TRANSCRIPT_BYTES;
pub const LEGACY_TITLE_SCAN_BYTES: usize = 512 * 1024;
pub const MAX_META_BYTES: usize = 1 * 1024 * 1024;
pub const MAX_CUSTOM_TITLE_BYTES: usize = 256;

pub const TitleValidationError = error{
    TitleTooLong,
    InvalidCustomTitle,
};

pub const MetaMutationError = error{
    NotFound,
    NotDirectory,
    SessionOpen,
    HandoffInProgress,
    LockBusy,
    UnsupportedTranscriptFormat,
    InvalidMeta,
    MetaTooLarge,
    TitleTooLong,
    InvalidCustomTitle,
    AccessDenied,
    NoSpace,
    NoParentDir,
    PathTooLong,
    OpenFailed,
    ReadFailed,
    WriteFailed,
    SyncFailed,
    RenameFailed,
    OutOfMemory,
};

fn isTitleWhitespace(cp: u21) bool {
    return cp == ' ' or
        cp == 0x00a0 or
        cp == 0x1680 or
        (cp >= 0x2000 and cp <= 0x200a) or
        cp == 0x202f or
        cp == 0x205f or
        cp == 0x3000 or
        cp == 0xfeff;
}
pub fn validateCustomTitle(title: []const u8) TitleValidationError!void {
    if (title.len == 0) return;
    if (title.len > MAX_CUSTOM_TITLE_BYTES) return error.TitleTooLong;
    if (!std.unicode.utf8ValidateSlice(title)) return error.InvalidCustomTitle;
    var has_non_ws = false;
    var iter = std.unicode.Utf8View.initUnchecked(title).iterator();
    while (iter.nextCodepoint()) |cp| {
        if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) return error.InvalidCustomTitle;
        if (cp == 0x2028 or cp == 0x2029) return error.InvalidCustomTitle;
        if ((cp >= 0x202a and cp <= 0x202e) or (cp >= 0x2066 and cp <= 0x2069) or cp == 0x200e or cp == 0x200f or cp == 0x061c) {
            return error.InvalidCustomTitle;
        }
        if (!isTitleWhitespace(cp)) has_non_ws = true;
    }
    if (!has_non_ws) return error.InvalidCustomTitle;
}

pub fn createdAtMsFromSessionId(id: []const u8) ?i64 {
    if (SessionId.fromSlice(id) == null) return null;
    const raw = std.fmt.parseInt(u64, id[0..16], 16) catch return null;
    if (raw == 0) return null;
    return std.math.cast(i64, raw);
}

/// genSessionId 是 session_id.gen 的兼容别名(保留供既有调用方;新代码直接用 session_id.gen)。
pub fn genSessionId() SessionId {
    return session_id_mod.gen();
}

/// 计算 cwd hash（xxhash64 lo 32 位 hex + hi 32 位 hex）。
pub fn hashCwd(cwd: []const u8) [16]u8 {
    return ppaths.hashCwd(cwd);
}

pub const CwdHashes = ppaths.CwdHashes;
const normalizeCanonicalSessionCwd = ppaths.normalizeCanonicalSessionCwd;

pub fn canonicalSessionCwd(allocator: std.mem.Allocator, raw_cwd: []const u8) error{ InvalidCwd, OutOfMemory }![]u8 {
    return ppaths.canonicalSessionCwd(allocator, raw_cwd);
}

pub const ResolvedSessionPath = struct {
    path: []u8,
    cwd_hash: [16]u8,
    is_legacy_root: bool,
    is_legacy_hash: bool,

    pub fn deinit(self: ResolvedSessionPath, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
    }
};

pub fn sessionCwdHash(allocator: std.mem.Allocator, raw_cwd: []const u8) error{OutOfMemory}![16]u8 {
    return ppaths.sessionCwdHash(allocator, raw_cwd);
}

pub fn sessionCwdHashesForStyle(
    allocator: std.mem.Allocator,
    raw_cwd: []const u8,
    resolved_cwd: ?[]const u8,
    windows_style: bool,
) error{OutOfMemory}!CwdHashes {
    return ppaths.sessionCwdHashesForStyle(allocator, raw_cwd, resolved_cwd, windows_style);
}

pub fn sessionCwdHashes(allocator: std.mem.Allocator, raw_cwd: []const u8) error{OutOfMemory}!CwdHashes {
    return ppaths.sessionCwdHashes(allocator, raw_cwd);
}

pub fn lexicalSessionCwdHashes(allocator: std.mem.Allocator, raw_cwd: []const u8) error{OutOfMemory}!CwdHashes {
    return sessionCwdHashesForStyle(allocator, raw_cwd, null, @import("builtin").os.tag == .windows or isWindowsStylePath(raw_cwd));
}

pub fn projectDirForHash(allocator: std.mem.Allocator, state_root: StateRoot, cwd_hash: []const u8) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/projects/{s}", .{ state_root.path, cwd_hash });
}

pub fn sessionDirForHash(
    allocator: std.mem.Allocator,
    state_root: StateRoot,
    cwd_hash: []const u8,
    sid: SessionId,
) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/projects/{s}/{s}", .{ state_root.path, cwd_hash, sid.bytes[0..] });
}

fn sessionDirHasPayload(dir: []const u8) bool {
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    if (std.fmt.bufPrintZ(&path_buf, "{s}/meta.json", .{dir})) |meta_z| {
        if (pfs.exists(meta_z.ptr)) return true;
    } else |_| {}
    if (std.fmt.bufPrintZ(&path_buf, "{s}/transcript.jsonl", .{dir})) |tr_z| {
        if (pfs.exists(tr_z.ptr)) return true;
    } else |_| {}
    return false;
}

fn sessionDirIsDirectory(dir: []const u8) bool {
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const dir_z = std.fmt.bufPrintZ(&path_buf, "{s}", .{dir}) catch return false;
    const st = pfs.statNoFollow(dir_z.ptr) catch return false;
    return st.kind == .directory;
}

pub fn resolveExistingSessionDirForHashes(
    allocator: std.mem.Allocator,
    sessions_root: StateRoot,
    legacy_root: ?StateRoot,
    hashes: CwdHashes,
    sid: SessionId,
) error{OutOfMemory}!?ResolvedSessionPath {
    const marked_deleted = isSessionDeleted(sessions_root.path, sid.asSlice());
    const legacy_hashes: []const [16]u8 = if (marked_deleted) &.{} else hashes.legacySlice();
    const has_distinct_legacy = if (legacy_root) |lr|
        lr.path.len > 0 and !std.mem.eql(u8, lr.path, sessions_root.path) and !marked_deleted
    else
        false;

    const canon_new = try sessionDirForHash(allocator, sessions_root, hashes.canonical[0..], sid);
    if (sessionDirHasPayload(canon_new)) {
        return .{ .path = canon_new, .cwd_hash = hashes.canonical, .is_legacy_root = false, .is_legacy_hash = false };
    }
    allocator.free(canon_new);

    for (legacy_hashes) |legacy_hash| {
        const legacy_new = try sessionDirForHash(allocator, sessions_root, legacy_hash[0..], sid);
        if (sessionDirHasPayload(legacy_new)) {
            return .{ .path = legacy_new, .cwd_hash = legacy_hash, .is_legacy_root = false, .is_legacy_hash = true };
        }
        allocator.free(legacy_new);
    }

    if (has_distinct_legacy) {
        const lr = legacy_root.?;
        const canon_old = try sessionDirForHash(allocator, lr, hashes.canonical[0..], sid);
        if (sessionDirHasPayload(canon_old)) {
            return .{ .path = canon_old, .cwd_hash = hashes.canonical, .is_legacy_root = true, .is_legacy_hash = false };
        }
        allocator.free(canon_old);

        for (legacy_hashes) |legacy_hash| {
            const legacy_old = try sessionDirForHash(allocator, lr, legacy_hash[0..], sid);
            if (sessionDirHasPayload(legacy_old)) {
                return .{ .path = legacy_old, .cwd_hash = legacy_hash, .is_legacy_root = true, .is_legacy_hash = true };
            }
            allocator.free(legacy_old);
        }
    }

    const canon_new_dir = try sessionDirForHash(allocator, sessions_root, hashes.canonical[0..], sid);
    if (sessionDirIsDirectory(canon_new_dir)) {
        return .{ .path = canon_new_dir, .cwd_hash = hashes.canonical, .is_legacy_root = false, .is_legacy_hash = false };
    }
    allocator.free(canon_new_dir);

    for (legacy_hashes) |legacy_hash| {
        const legacy_new_dir = try sessionDirForHash(allocator, sessions_root, legacy_hash[0..], sid);
        if (sessionDirIsDirectory(legacy_new_dir)) {
            return .{ .path = legacy_new_dir, .cwd_hash = legacy_hash, .is_legacy_root = false, .is_legacy_hash = true };
        }
        allocator.free(legacy_new_dir);
    }

    return null;
}

pub fn resolveExistingSessionDirWithLegacyRoot(
    allocator: std.mem.Allocator,
    sessions_root: StateRoot,
    legacy_root: ?StateRoot,
    cwd: []const u8,
    sid: SessionId,
) error{OutOfMemory}!?ResolvedSessionPath {
    const hashes = try sessionCwdHashes(allocator, cwd);
    return resolveExistingSessionDirForHashes(allocator, sessions_root, legacy_root, hashes, sid);
}

pub fn resolveExistingSessionDir(
    allocator: std.mem.Allocator,
    state_root: StateRoot,
    cwd: []const u8,
    sid: SessionId,
) error{OutOfMemory}!?[]u8 {
    const found = (try resolveExistingSessionDirWithLegacyRoot(allocator, state_root, null, cwd, sid)) orelse return null;
    return found.path;
}

pub fn projectDir(allocator: std.mem.Allocator, state_root: StateRoot, cwd: []const u8) error{OutOfMemory}![]u8 {
    const cwd_hash = try sessionCwdHash(allocator, cwd);
    return projectDirForHash(allocator, state_root, cwd_hash[0..]);
}

pub fn sessionDir(
    allocator: std.mem.Allocator,
    state_root: StateRoot,
    cwd: []const u8,
    sid: SessionId,
) error{OutOfMemory}![]u8 {
    const cwd_hash = try sessionCwdHash(allocator, cwd);
    return sessionDirForHash(allocator, state_root, cwd_hash[0..], sid);
}

pub fn isWindowsStylePath(path: []const u8) bool {
    if (path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and (path[2] == '\\' or path[2] == '/')) return true;
    if (path.len >= 2 and path[0] == '\\' and path[1] == '\\') return true;
    return false;
}

fn isAbsoluteFolderPath(path: []const u8) bool {
    if (path.len == 0) return false;
    return path[0] == '/' or isWindowsStylePath(path);
}

pub fn verifyFolderPathMatchesHash(
    allocator: std.mem.Allocator,
    path: []const u8,
    dir_hash: []const u8,
) error{OutOfMemory}!bool {
    if (path.len == 0 or path.len >= std.fs.max_path_bytes) return false;
    if (dir_hash.len != 16) return false;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return false;
    if (!isAbsoluteFolderPath(path)) return false;
    const windows_style = @import("builtin").os.tag == .windows or isWindowsStylePath(path);
    const hashes = try sessionCwdHashesForStyle(allocator, path, null, windows_style);
    if (std.mem.eql(u8, &hashes.canonical, dir_hash)) return true;
    for (hashes.legacySlice()) |legacy| {
        if (std.mem.eql(u8, &legacy, dir_hash)) return true;
    }
    return false;
}

pub fn readVerifiedFolderPath(
    allocator: std.mem.Allocator,
    project_dir: []const u8,
    dir_hash: []const u8,
) error{OutOfMemory}!?[]u8 {
    if (dir_hash.len != 16) return null;
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const file_z = std.fmt.bufPrintZ(&path_buf, "{s}/{s}", .{ project_dir, FOLDER_META_NAME }) catch return null;
    const st = pfs.statNoFollow(file_z.ptr) catch return null;
    if (st.kind != .regular or st.size == 0 or st.size > MAX_FOLDER_META_BYTES) return null;

    const fd = pfs.openReadSharedNoFollow(file_z.ptr);
    if (fd < 0) return null;
    defer _ = pfs.close(fd);

    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(allocator);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = pfs.read(fd, &chunk);
        if (n < 0) return null;
        if (n == 0) break;
        const count: usize = @intCast(n);
        if (raw.items.len + count > MAX_FOLDER_META_BYTES) return null;
        try raw.appendSlice(allocator, chunk[0..count]);
    }
    if (!std.unicode.utf8ValidateSlice(raw.items)) return null;

    var parsed = json_depth.parseFromSlice(std.json.Value, allocator, raw.items, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const obj = parsed.value.object;
    const schema_val = obj.get("schema_version") orelse return null;
    if (schema_val != .string or !std.mem.eql(u8, schema_val.string, FOLDER_META_SCHEMA)) return null;
    const path_val = obj.get("path") orelse return null;
    if (path_val != .string) return null;
    if (!try verifyFolderPathMatchesHash(allocator, path_val.string, dir_hash)) return null;
    return try allocator.dupe(u8, path_val.string);
}

pub fn hasVerifiedCanonicalFolderRecord(
    allocator: std.mem.Allocator,
    sessions_root: StateRoot,
    dir_hash: []const u8,
) error{OutOfMemory}!bool {
    const proj_dir = try projectDirForHash(allocator, sessions_root, dir_hash);
    defer allocator.free(proj_dir);
    const recorded = (try readVerifiedFolderPath(allocator, proj_dir, dir_hash)) orelse return false;
    defer allocator.free(recorded);
    const windows_style = @import("builtin").os.tag == .windows or isWindowsStylePath(recorded);
    const hashes = try sessionCwdHashesForStyle(allocator, recorded, null, windows_style);
    return std.mem.eql(u8, &hashes.canonical, dir_hash);
}

pub fn hasAnySessionInOtherProjectDir(
    allocator: std.mem.Allocator,
    sessions_root: StateRoot,
    legacy_root: ?StateRoot,
    excluded_hashes: CwdHashes,
    ids: []const SessionId,
) error{OutOfMemory}!bool {
    if (ids.len == 0) return false;
    var roots_buf: [2]StateRoot = undefined;
    var roots_len: usize = 0;
    roots_buf[roots_len] = sessions_root;
    roots_len += 1;
    if (legacy_root) |lr| {
        if (lr.path.len > 0 and !std.mem.eql(u8, lr.path, sessions_root.path)) {
            roots_buf[roots_len] = lr;
            roots_len += 1;
        }
    }
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    for (roots_buf[0..roots_len]) |root| {
        const projects_z = try std.fmt.allocPrintSentinel(allocator, "{s}/projects", .{root.path}, 0);
        defer allocator.free(projects_z);
        const projects_st = pfs.statNoFollow(projects_z.ptr) catch |err| switch (err) {
            error.NotFound => continue,
            error.Unavailable => return true,
        };
        if (projects_st.kind != .directory and projects_st.kind != .symlink) return true;
        var it = pdir.open(projects_z.ptr) orelse {
            if (isNotFoundErrno()) continue;
            return true;
        };
        defer pdir.close(&it);
        while (pdir.next(&it)) |ent| {
            if (!isSafeProjectDirName(ent.name)) continue;
            if (isCurrentFolderHash(excluded_hashes, ent.name)) continue;
            for (ids) |id| {
                const session_z = std.fmt.bufPrintZ(&path_buf, "{s}/projects/{s}/{s}", .{ root.path, ent.name, id.asSlice() }) catch return true;
                _ = pfs.statNoFollow(session_z.ptr) catch |err| switch (err) {
                    error.NotFound => continue,
                    error.Unavailable => return true,
                };
                return true;
            }
        }
        if (pdir.cutShort(&it)) return true;
    }
    return false;
}

fn canonicalFolderPathForRecord(allocator: std.mem.Allocator, raw_cwd: []const u8) error{OutOfMemory}!?[]u8 {
    if (canonicalSessionCwd(allocator, raw_cwd)) |canon| {
        return canon;
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidCwd => {},
    }
    const windows_style = @import("builtin").os.tag == .windows or isWindowsStylePath(raw_cwd);
    if (!isAbsoluteFolderPath(raw_cwd)) return null;
    if (normalizeCanonicalSessionCwd(allocator, raw_cwd, windows_style)) |norm| {
        return norm;
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidCwd => return null,
    }
}

fn writeFolderRecordAtomic(
    allocator: std.mem.Allocator,
    project_dir: []const u8,
    dir_hash: []const u8,
    canonical_path: []const u8,
) void {
    if (dir_hash.len != 16) return;
    if (!(verifyFolderPathMatchesHash(allocator, canonical_path, dir_hash) catch return)) return;

    var dir_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const dir_z = std.fmt.bufPrintZ(&dir_buf, "{s}", .{project_dir}) catch return;
    const dir_st = pfs.statNoFollow(dir_z.ptr) catch return;
    if (dir_st.kind != .directory) return;

    if (readVerifiedFolderPath(allocator, project_dir, dir_hash) catch return) |existing| {
        allocator.free(existing);
        return;
    }

    const encoded = std.json.Stringify.valueAlloc(allocator, .{
        .schema_version = FOLDER_META_SCHEMA,
        .path = canonical_path,
    }, .{}) catch return;
    defer allocator.free(encoded);

    const payload = std.fmt.allocPrint(allocator, "{s}\n", .{encoded}) catch return;
    defer allocator.free(payload);

    const seq = folder_meta_tmp_seq.fetchAdd(1, .monotonic);
    var tmp_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const tmp_z = std.fmt.bufPrintZ(&tmp_buf, "{s}/{s}.{d}.{d}.tmp", .{
        project_dir,
        FOLDER_META_NAME,
        platform_process.currentPid(),
        seq,
    }) catch return;
    const fd = pfs.open(tmp_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return;

    const ok = pfs.writeAll(fd, payload) and (blk: {
        pfs.fsyncChecked(fd) catch break :blk false;
        break :blk true;
    });
    _ = pfs.close(fd);
    if (!ok) {
        pfs.unlinkPath(tmp_z.ptr) catch {};
        return;
    }

    var dst_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const dst_z = std.fmt.bufPrintZ(&dst_buf, "{s}/{s}", .{ project_dir, FOLDER_META_NAME }) catch {
        pfs.unlinkPath(tmp_z.ptr) catch {};
        return;
    };
    if (pfs.renameReplace(tmp_z.ptr, dst_z.ptr) != 0) {
        pfs.unlinkPath(tmp_z.ptr) catch {};
    }
}

pub fn ensureFolderRecord(allocator: std.mem.Allocator, state_root: StateRoot, cwd: []const u8) void {
    const canonical = (canonicalFolderPathForRecord(allocator, cwd) catch return) orelse return;
    defer allocator.free(canonical);
    const cwd_hash = hashCwd(canonical);
    const proj_dir = projectDirForHash(allocator, state_root, cwd_hash[0..]) catch return;
    defer allocator.free(proj_dir);
    writeFolderRecordAtomic(allocator, proj_dir, cwd_hash[0..], canonical);
}

pub const Metadata = struct {
    model: []const u8, // borrowed slice; don't free
    last_modified_ns: i128,
    message_count: usize,
    title_guess: []const u8, // borrowed
};

pub const FlushError = enum {
    permission_denied,
    no_space,
    path_not_found,
    path_too_long,
    lock_busy,
    unsupported_format,
    out_of_memory,
    io_error,
};

pub const FlushOutcome = union(enum) {
    written,
    meta_failed: FlushError,
    failed: FlushError,
};

pub fn unsavedTurn(outcome: FlushOutcome) ?[]const u8 {
    return switch (outcome) {
        .written => null,
        .meta_failed => |err| switch (err) {
            .no_space, .io_error => "This turn is saved in the session. The session's title and other details are not up to date yet; the disk may be full.",
            inline else => |reason| "This turn is saved in the session. The session's title and other details are not up to date yet: " ++ @tagName(reason) ++ ".",
        },
        .failed => |err| switch (err) {
            .no_space, .io_error => "This turn was not saved in the session. The disk may be full.",
            inline else => |reason| "This turn was not saved in the session: " ++ @tagName(reason) ++ ".",
        },
    };
}

pub const DeleteError = error{
    NotFound,
    NotDirectory,
    LockBusy,
    SessionOpen,
    HandoffInProgress,
    ContentChanged,
    AccessDenied,
    PathTooLong,
    NoSpace,
    DeleteFailed,
    OutOfMemory,
};

fn isAccessErrno() bool {
    return pfs.lastErrnoIs(.ACCES) or pfs.lastErrnoIs(.PERM) or pfs.lastErrnoIs(.ROFS);
}

fn isNotFoundErrno() bool {
    return pfs.lastErrnoIs(.NOENT) or pfs.lastErrnoIs(.NOTDIR);
}

fn errnoOpenError() error{ AccessDenied, NoSpace, NoParentDir, PathTooLong, OpenFailed } {
    if (isAccessErrno()) return error.AccessDenied;
    if (pfs.lastErrnoIsNoSpace()) return error.NoSpace;
    if (isNotFoundErrno()) return error.NoParentDir;
    if (pfs.lastErrnoIs(.NAMETOOLONG)) return error.PathTooLong;
    return error.OpenFailed;
}

fn errnoWriteError() error{ AccessDenied, NoSpace, WriteFailed } {
    if (pfs.lastErrnoIsNoSpace()) return error.NoSpace;
    if (isAccessErrno()) return error.AccessDenied;
    return error.WriteFailed;
}

fn errnoSyncError() error{ NoSpace, SyncFailed } {
    if (pfs.lastErrnoIsNoSpace()) return error.NoSpace;
    return error.SyncFailed;
}

fn errnoRenameError() error{ AccessDenied, NoSpace, NoParentDir, RenameFailed } {
    if (isAccessErrno()) return error.AccessDenied;
    if (pfs.lastErrnoIsNoSpace()) return error.NoSpace;
    if (isNotFoundErrno()) return error.NoParentDir;
    return error.RenameFailed;
}

fn classifyFlushError(err: anyerror) FlushError {
    return switch (err) {
        error.AccessDenied => .permission_denied,
        error.NoSpace => .no_space,
        error.NoParentDir => .path_not_found,
        error.PathTooLong, error.NoSpaceLeft => .path_too_long,
        error.LockBusy => .lock_busy,
        error.UnsupportedTranscriptFormat => .unsupported_format,
        error.OutOfMemory => .out_of_memory,
        else => .io_error,
    };
}

pub const Writer = struct {
    allocator: std.mem.Allocator,
    /// session 目录（owned）。basename 就是 session_id，想展示给用户时从这里 parse。
    dir: []const u8,
    /// transcript 文件 fd；FD_UNSET 表未打开（首次 flush 时懒打开）
    fd: pfs.Fd = FD_UNSET,
    /// 已刷盘的 message 数；下次 flush 从这里开始
    flushed_count: usize = 0,
    /// 上次 flush 时见到的 conversation.shrink_epoch(前缀破坏代数;不等 → 全量重写)。
    seen_shrink_epoch: u64 = 0,
    model: []const u8, // borrowed (session 期间不变)
    writer_product: []const u8 = DEFAULT_WRITER_PRODUCT,
    /// The file may differ from the version saved last: a failed save could
    /// not be taken back. The next flush must replace the file from the
    /// in-memory conversation before appending.
    needs_repair: bool = false,
    meta_owed: bool = false,
    flush_mutex: sync.Mutex = .{},
    session_lock: session_lock.SessionLock = .{},
    digest: ?content_id.Transcript = null,
    content: ?ContentId = null,
    folder_cwd: ?[]u8 = null,

    /// "fd 未打开" 哨兵值。POSIX 约定负 fd 无效。
    const FD_UNSET: pfs.Fd = -1;

    pub fn init(
        allocator: std.mem.Allocator,
        cwd: []const u8,
        /// The host's state root (util/state_root.zig), not its home.
        state_root: StateRoot,
        model: []const u8,
        /// 会话 id(由 App 传入,统一 App.session_id 与 transcript 目录名)。
        sid: SessionId,
    ) !Writer {
        return initWithLock(allocator, cwd, state_root, model, sid, .{});
    }

    pub fn initWithLock(
        allocator: std.mem.Allocator,
        cwd: []const u8,
        state_root: StateRoot,
        model: []const u8,
        sid: SessionId,
        lock_options: session_lock.AcquireOptions,
    ) !Writer {
        const dir = try sessionDir(allocator, state_root, cwd, sid);
        errdefer allocator.free(dir);

        try checkWritableFormat(dir, allocator);
        try util_fs.mkdirParents(dir);

        var held_lock = try session_lock.SessionLock.acquireWith(dir, lock_options);
        errdefer held_lock.release();
        const is_new = !hasTranscriptFile(dir);

        const folder_cwd = canonicalFolderPathForRecord(allocator, cwd) catch null;
        if (folder_cwd) |canon| {
            if (std.fs.path.dirname(dir)) |proj_dir| {
                const dir_hash = std.fs.path.basename(proj_dir);
                writeFolderRecordAtomic(allocator, proj_dir, dir_hash, canon);
            }
        }

        log.info("transcript", "session dir={s}", .{dir});
        return .{
            .allocator = allocator,
            .dir = dir,
            .model = model,
            .fd = FD_UNSET,
            .flushed_count = 0,
            .session_lock = held_lock,
            .digest = if (is_new) .{} else null,
            .content = if (is_new) .none else null,
            .folder_cwd = folder_cwd,
        };
    }

    pub fn openExisting(
        allocator: std.mem.Allocator,
        dir_owned: []const u8,
        model: []const u8,
        already_flushed: usize,
    ) !Writer {
        return openExistingAcquiring(allocator, dir_owned, model, already_flushed, .{});
    }

    pub fn openExistingAcquiring(
        allocator: std.mem.Allocator,
        dir_owned: []const u8,
        model: []const u8,
        already_flushed: usize,
        lock_options: session_lock.AcquireOptions,
    ) !Writer {
        try checkWritableFormat(dir_owned, allocator);
        const held_lock = try session_lock.SessionLock.acquireWith(dir_owned, lock_options);
        return openExistingWithLock(allocator, dir_owned, model, already_flushed, held_lock);
    }

    pub fn setWriterProduct(self: *Writer, product: []const u8) void {
        self.flush_mutex.lock();
        defer self.flush_mutex.unlock();
        self.writer_product = if (product.len > 0) product else DEFAULT_WRITER_PRODUCT;
    }

    pub fn setModel(self: *Writer, model: []const u8) void {
        self.flush_mutex.lock();
        defer self.flush_mutex.unlock();
        self.model = model;
    }

    pub fn setFolderCwd(self: *Writer, cwd: []const u8) void {
        self.flush_mutex.lock();
        defer self.flush_mutex.unlock();
        const canon = (canonicalFolderPathForRecord(self.allocator, cwd) catch return) orelse return;
        if (self.folder_cwd) |prev| self.allocator.free(prev);
        self.folder_cwd = canon;
        const proj_dir = std.fs.path.dirname(self.dir) orelse return;
        const dir_hash = std.fs.path.basename(proj_dir);
        writeFolderRecordAtomic(self.allocator, proj_dir, dir_hash, canon);
    }

    fn ensureFolderRecordBestEffort(self: *const Writer) void {
        const canon = self.folder_cwd orelse return;
        const proj_dir = std.fs.path.dirname(self.dir) orelse return;
        var dst_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const dst_z = std.fmt.bufPrintZ(&dst_buf, "{s}/{s}", .{ proj_dir, FOLDER_META_NAME }) catch return;
        if (pfs.exists(dst_z.ptr)) return;
        const dir_hash = std.fs.path.basename(proj_dir);
        writeFolderRecordAtomic(self.allocator, proj_dir, dir_hash, canon);
    }

    pub fn openExistingWithLock(
        allocator: std.mem.Allocator,
        dir_owned: []const u8,
        model: []const u8,
        already_flushed: usize,
        held_lock: session_lock.SessionLock,
    ) Writer {
        return .{
            .allocator = allocator,
            .dir = dir_owned,
            .model = model,
            .fd = FD_UNSET,
            .flushed_count = already_flushed,
            .session_lock = held_lock,
        };
    }

    pub fn follow(self: *Writer, saved: SavedVersion) void {
        self.flush_mutex.lock();
        defer self.flush_mutex.unlock();
        self.digest = saved.digest;
        self.content = saved.content;
    }

    pub fn notePhase(self: *const Writer, phase: session_lock.Phase) void {
        self.session_lock.publish(&.{ .phase = phase, .phase_wall_ns = util_time.nowWallNs() }) catch
            log.warn("session_lock", "the session's occupancy record could not be updated", .{});
    }

    pub fn contentId(self: *Writer) ?ContentId {
        self.flush_mutex.lock();
        defer self.flush_mutex.unlock();
        return self.content;
    }

    pub fn resetForResumed(self: *Writer, model: []const u8, already_flushed: usize) void {
        self.flush_mutex.lock();
        defer self.flush_mutex.unlock();
        if (self.fd != FD_UNSET) {
            _ = pfs.close(self.fd);
            self.fd = FD_UNSET;
        }
        self.model = model;
        self.flushed_count = already_flushed;
        self.seen_shrink_epoch = 0;
        self.needs_repair = false;
    }

    pub fn deinit(self: *Writer) void {
        if (self.fd != FD_UNSET) _ = pfs.close(self.fd);
        self.session_lock.release();
        if (self.folder_cwd) |cwd| self.allocator.free(cwd);
        self.allocator.free(self.dir);
    }

    /// The Conversation this Writer follows was replaced wholesale (a Session
    /// started over under the same ID): the next flush rewrites the file from
    /// it instead of appending after records that no longer belong to it.
    pub fn rewriteOnNextFlush(self: *Writer) void {
        self.flush_mutex.lock();
        defer self.flush_mutex.unlock();
        self.needs_repair = true;
    }

    pub fn flush(self: *Writer, conversation: *const Conversation) void {
        _ = self.flushWithOutcome(conversation);
    }

    pub fn flushWithOutcome(self: *Writer, conversation: *const Conversation) FlushOutcome {
        self.flush_mutex.lock();
        defer self.flush_mutex.unlock();
        var taken_back = false;
        const meta_error = self.flushImpl(conversation, .{}, &taken_back) catch |err|
            return .{ .failed = self.noteFailedFlush(err, taken_back) };
        return if (meta_error) |err| .{ .meta_failed = err } else .written;
    }

    fn noteFailedFlush(self: *Writer, err: anyerror, taken_back: bool) FlushError {
        if (!taken_back) self.needs_repair = true;
        log.warn("transcript", "flush failed: {s}", .{@errorName(err)});
        return classifyFlushError(err);
    }

    const RunFlush = enum { written, nothing_new, lock_busy, failed };

    fn flushDuringRun(self: *Writer, conversation: *const Conversation, max_wait_ms: i64) RunFlush {
        const deadline = util_time.nowMs() + max_wait_ms;
        while (!self.flush_mutex.tryLock()) {
            if (util_time.nowMs() >= deadline) return .lock_busy;
            util_time.sleepMs(1);
        }
        defer self.flush_mutex.unlock();
        if (!self.owesSave(conversation)) return .nothing_new;
        var taken_back = false;
        const meta_error = self.flushImpl(conversation, .{ .max_wait_ms = @max(0, deadline - util_time.nowMs()) }, &taken_back) catch |err| {
            if (err == error.LockBusy) return .lock_busy;
            _ = self.noteFailedFlush(err, taken_back);
            return .failed;
        };
        return if (meta_error == null) .written else .failed;
    }

    fn owesSave(self: *const Writer, conversation: *const Conversation) bool {
        return self.needs_repair or self.meta_owed or self.flushed_count != conversation.messages.items.len or
            self.seen_shrink_epoch != conversation.shrink_epoch;
    }

    fn owesImage(self: *const Writer, conversation: *const Conversation) bool {
        const messages = conversation.messages.items;
        for (messages[@min(self.flushed_count, messages.len)..]) |m| for (m.blocks) |b| switch (b) {
            .image => return true,
            .tool_result => |result| if (extractImageResult(result.content) != null) return true,
            else => {},
        };
        return false;
    }

    pub fn settleMeta(self: *Writer, conversation: *const Conversation) void {
        if (self.meta_owed) _ = self.flushWithOutcome(conversation);
    }

    const Saved = struct {
        size: u64,
        flushed_count: usize,
        digest: ?content_id.Transcript,
    };

    fn takeBack(self: *Writer, saved: Saved) bool {
        if (!self.session_lock.isHeldFor(self.dir)) return false;
        setFileSize(self.fd, saved.size) catch return false;
        pfs.fsyncChecked(self.fd) catch return false;
        self.flushed_count = saved.flushed_count;
        self.digest = saved.digest;
        return true;
    }

    fn setFileSize(fd: pfs.Fd, size: u64) error{ResizeFailed}!void {
        if (@import("builtin").is_test) if (testing_hooks.set_size) |hook| return hook(fd, size);
        return pfs.setSize(fd, size);
    }

    fn flushImpl(self: *Writer, conversation: *const Conversation, waits: file_lock.Options, taken_back: *bool) !?FlushError {
        const fields = metaFields(self.model, conversation);
        const pre_meta = try prepareMetaBytes(self.allocator, self.dir, fields, self.writer_product, false);
        self.allocator.free(pre_meta);

        var lock_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const lock_path = try std.fmt.bufPrint(&lock_buf, "{s}/transcript.jsonl", .{self.dir});
        var lock = try file_lock.acquire(lock_path, waits);
        defer lock.release();
        defer if (self.fd != FD_UNSET) {
            _ = pfs.close(self.fd);
            self.fd = FD_UNSET;
        };
        const locked_meta = try prepareMetaBytes(self.allocator, self.dir, fields, self.writer_product, false);
        defer self.allocator.free(locked_meta);
        // A previous flush may have opened the old inode. Another process can
        // atomically replace the pathname while this writer is idle; reopen
        // under the inter-process lock so appends always target the current
        // transcript rather than an unlinked stale inode.
        if (self.fd != FD_UNSET) {
            _ = pfs.close(self.fd);
            self.fd = FD_UNSET;
        }
        // A failed save that `takeBack` could not undo may have left part of
        // a record. Rebuild from the authoritative Conversation before
        // attempting another append so retries never duplicate a record.
        const replaces = self.needs_repair or self.seen_shrink_epoch != conversation.shrink_epoch;
        // meta.json is written out beside the old one before the conversation
        // is touched, so that afterwards only a rename is left to fail. A
        // rewrite without it would leave a new conversation with the old
        // compaction state; an append leaves that state as it is.
        const stage_error = failureOf(stageMetaFile(self.dir, locked_meta));
        errdefer discardStagedMeta(self.dir);
        if (replaces) if (stage_error) |err| {
            if (!self.needs_repair) taken_back.* = true;
            return err;
        };
        const may_clear_deletion = self.flushed_count == 0 and conversation.messages.items.len > 0;
        var deletion: ?ForgottenDeletion = if (may_clear_deletion) deletionFromDir(self.dir) else null;
        var persisted = false;
        errdefer if (!persisted) if (deletion) |*forgotten| forgotten.remember(self.allocator);
        if (self.needs_repair) {
            if (deletion) |*forgotten| forgotten.forget() catch |err| {
                taken_back.* = true;
                return err;
            };
            try self.rewriteAll(conversation);
            persisted = true;
            self.needs_repair = false;
            self.seen_shrink_epoch = conversation.shrink_epoch;
        }
        if (self.seen_shrink_epoch != conversation.shrink_epoch) {
            if (deletion) |*forgotten| forgotten.forget() catch |err| {
                taken_back.* = true;
                return err;
            };
            self.rewriteAll(conversation) catch |err| {
                taken_back.* = true;
                return err;
            };
            persisted = true;
            self.seen_shrink_epoch = conversation.shrink_epoch;
        }
        const meta_only = !replaces and self.flushed_count == conversation.messages.items.len and self.flushed_count > 0;
        const compaction_changed = meta_only and self.compactionDiffersFromDisk(conversation);
        if (compaction_changed) {
            if (stage_error) |err| {
                self.meta_owed = true;
                taken_back.* = true;
                return err;
            }
            installStagedMeta(self.dir) catch |err| {
                discardStagedMeta(self.dir);
                self.meta_owed = true;
                taken_back.* = true;
                return err;
            };
            self.meta_owed = false;
            self.content = if (self.digest) |*digest| digest.with(conversation.compact_boundary, conversation.compact_summary) else null;
            return null;
        }
        if (!replaces and !meta_only) {
            if (deletion) |*forgotten| forgotten.forget() catch |err| {
                taken_back.* = true;
                return err;
            };
            try self.appendNew(conversation, taken_back);
            persisted = true;
        }

        const meta_error: ?anyerror = stage_error orelse failureOf(installStagedMeta(self.dir));
        if (meta_error) |err| {
            discardStagedMeta(self.dir);
            self.meta_owed = true;
            self.content = self.contentOnDisk(conversation) orelse self.content;
            log.warn("transcript", "the turn is saved, its meta.json is not: {s}", .{@errorName(err)});
            return classifyFlushError(err);
        }
        self.meta_owed = false;
        self.content = if (self.digest) |*digest| digest.with(conversation.compact_boundary, conversation.compact_summary) else null;
        self.ensureFolderRecordBestEffort();
        return null;
    }

    fn compactionDiffersFromDisk(self: *const Writer, conversation: *const Conversation) bool {
        const read = readMetaJsonWithSize(self.dir, self.allocator, false) catch return conversation.compact_boundary != 0 or conversation.compact_summary != null;
        var parsed = read.parsed;
        defer parsed.deinit();
        const saved = compactStateIn(&parsed.value.object);
        return saved.boundary != conversation.compact_boundary or !optionalBytesEql(saved.summary, conversation.compact_summary);
    }

    fn contentOnDisk(self: *const Writer, conversation: *const Conversation) ?ContentId {
        const digest = if (self.digest) |*known| known else return null;
        const read = readMetaJsonWithSize(self.dir, self.allocator, false) catch |err| return switch (err) {
            error.NotFound => digest.with(0, null),
            else => null,
        };
        var parsed = read.parsed;
        defer parsed.deinit();
        const saved = compactStateIn(&parsed.value.object);
        return digest.with(@min(saved.boundary, conversation.messages.items.len), saved.summary);
    }

    fn appendNew(self: *Writer, conversation: *const Conversation, taken_back: *bool) !void {
        var pbuf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const path = try std.fmt.bufPrint(&pbuf, "{s}/transcript.jsonl\x00", .{self.dir});
        self.fd = pfs.open(@ptrCast(path.ptr), .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, @as(std.c.mode_t, 0o600));
        if (self.fd < 0) {
            self.fd = FD_UNSET;
            return errnoOpenError();
        }
        const saved: Saved = .{
            .size = (try pfs.fileInfo(self.fd)).size,
            .flushed_count = self.flushed_count,
            .digest = self.digest,
        };
        errdefer taken_back.* = self.takeBack(saved);
        const messages = conversation.messages.items;
        while (self.flushed_count < messages.len) {
            const m = messages[self.flushed_count];
            try self.writeMessage(&m);
            self.flushed_count += 1;
        }

        // The transcript is the durable source of truth. Do this before
        // replacing meta.json, so a visible session entry never advertises a
        // message that is still only in the kernel page cache.
        pfs.fsyncChecked(self.fd) catch return errnoSyncError();
    }

    fn rewriteAll(self: *Writer, conversation: *const Conversation) !void {
        if (self.fd != FD_UNSET) {
            _ = pfs.close(self.fd);
            self.fd = FD_UNSET;
        }
        var tbuf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const tmp_path = try std.fmt.bufPrint(&tbuf, "{s}/transcript.jsonl.tmp\x00", .{self.dir});
        const tmp_fd = pfs.open(@ptrCast(tmp_path.ptr), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
        if (tmp_fd < 0) return errnoOpenError();
        errdefer pfs.unlinkPath(@ptrCast(tmp_path.ptr)) catch {};
        self.fd = tmp_fd;
        var next_digest: content_id.Transcript = .{};
        errdefer if (self.fd != FD_UNSET) {
            _ = pfs.close(self.fd);
            self.fd = FD_UNSET;
        };
        for (conversation.messages.items) |*m| try writeMessageTo(self.allocator, self.fd, m, &next_digest);
        pfs.fsyncChecked(self.fd) catch return errnoSyncError();
        _ = pfs.close(self.fd);
        self.fd = FD_UNSET;
        var pbuf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const path = try std.fmt.bufPrint(&pbuf, "{s}/transcript.jsonl\x00", .{self.dir});
        if (@import("builtin").is_test) if (testing_hooks.before_replace) |hook| try hook(self.fd);
        if (pfs.renameReplace(@ptrCast(tmp_path.ptr), @ptrCast(path.ptr)) != 0) return errnoRenameError();
        self.digest = next_digest;
        self.flushed_count = conversation.messages.items.len;
    }

    fn writeMessage(self: *Writer, m: *const msg_mod.Message) !void {
        try writeMessageTo(self.allocator, self.fd, m, if (self.digest) |*digest| digest else null);
    }

    fn writeMessageTo(allocator: std.mem.Allocator, fd: pfs.Fd, m: *const msg_mod.Message, digest: ?*content_id.Transcript) !void {
        var aw: std.Io.Writer.Allocating = .init(allocator);
        defer aw.deinit();
        try renderMessageJson(&aw.writer, m);
        try aw.writer.writeByte('\n');
        try writeAllFd(fd, aw.written());
        if (digest) |d| d.append(aw.written());
    }

    pub fn renderMessageJson(w: *std.Io.Writer, m: *const msg_mod.Message) !void {
        try w.writeAll("{\"role\":\"");
        try w.writeAll(roleStr(m.role));
        try w.print("\",\"delivered\":{s},", .{if (m.delivered) "true" else "false"});
        if (m.unknown_origin.len > 0) {
            try w.writeAll("\"origin\":");
            try util_json.writeJsonString(w, m.unknown_origin);
            try w.writeAll(",");
        } else if (m.origin != .participant) {
            try w.print("\"origin\":\"{s}\",", .{@tagName(m.origin)});
        }
        try w.writeAll("\"blocks\":[");
        for (m.blocks, 0..) |b, i| {
            if (i > 0) try w.writeAll(",");
            const extra = m.blockExtraJson(i) orelse "";
            switch (b) {
                .text => |t| {
                    try w.writeAll("{\"type\":\"text\",\"text\":");
                    try util_json.writeJsonString(w, t);
                    if (extra.len > 0) {
                        try w.writeAll(",");
                        try w.writeAll(extra);
                    }
                    try w.writeAll("}");
                },
                .tool_use => |tu| {
                    try w.writeAll("{\"type\":\"tool_use\",\"id\":");
                    try util_json.writeJsonString(w, tu.id);
                    try w.writeAll(",\"name\":");
                    try util_json.writeJsonString(w, tu.name);
                    try w.writeAll(",\"input\":");
                    try util_json.writeJsonString(w, tu.input);
                    if (extra.len > 0) {
                        try w.writeAll(",");
                        try w.writeAll(extra);
                    }
                    try w.writeAll("}");
                },
                .tool_result => |tr| {
                    try w.writeAll("{\"type\":\"tool_result\",\"tool_use_id\":");
                    try util_json.writeJsonString(w, tr.tool_use_id);
                    try w.writeAll(",\"content\":");
                    try util_json.writeJsonString(w, tr.content);
                    try w.print(",\"is_error\":{s},\"delivered\":{s}", .{ if (tr.is_error) "true" else "false", if (tr.delivered) "true" else "false" });
                    if (extra.len > 0) {
                        try w.writeAll(",");
                        try w.writeAll(extra);
                    }
                    try w.writeAll("}");
                },
                .thinking => |t| {
                    try w.writeAll("{\"type\":\"thinking\",\"thinking\":");
                    try util_json.writeJsonString(w, t);
                    if (extra.len > 0) {
                        try w.writeAll(",");
                        try w.writeAll(extra);
                    }
                    try w.writeAll("}");
                },
                .image => |img| {
                    try w.writeAll("{\"type\":\"image\",\"media_type\":");
                    try util_json.writeJsonString(w, img.media_type);
                    try w.writeAll(",\"data\":");
                    try util_json.writeJsonString(w, img.data);
                    if (extra.len > 0) {
                        try w.writeAll(",");
                        try w.writeAll(extra);
                    }
                    try w.writeAll("}");
                },
                .reasoning_item => |item| {
                    try w.writeAll("{\"type\":\"reasoning_item\",\"model\":");
                    try util_json.writeJsonString(w, item.model);
                    try w.writeAll(",\"item\":");
                    try util_json.writeJsonString(w, item.json);
                    if (extra.len > 0) {
                        try w.writeAll(",");
                        try w.writeAll(extra);
                    }
                    try w.writeAll("}");
                },
                .unknown => |raw| {
                    try w.writeAll(raw);
                },
            }
        }
        try w.writeAll("]");
        if (m.extra_json.len > 0) {
            try w.writeAll(",");
            try w.writeAll(m.extra_json);
        }
        try w.writeAll("}");
    }

    pub fn markFlushed(self: *Writer, conversation: *const Conversation) void {
        self.flush_mutex.lock();
        defer self.flush_mutex.unlock();
        self.flushed_count = conversation.messages.items.len;
        self.seen_shrink_epoch = conversation.shrink_epoch;
        self.needs_repair = false;
        self.meta_owed = false;
    }

    pub fn rename(self: *Writer, custom_title: []const u8) MetaMutationError!void {
        try validateCustomTitle(custom_title);
        self.flush_mutex.lock();
        defer self.flush_mutex.unlock();
        _ = try self.mutateMetaLocked(.{ .rename = custom_title });
    }

    pub fn renameAndReadTitles(self: *Writer, allocator: std.mem.Allocator, custom_title: []const u8) (MetaMutationError || error{OutOfMemory})!PersistedTitles {
        try validateCustomTitle(custom_title);
        self.flush_mutex.lock();
        defer self.flush_mutex.unlock();
        _ = try self.mutateMetaLocked(.{ .rename = custom_title });
        return (try self.readPersistedTitlesLocked(allocator)) orelse error.InvalidMeta;
    }
    pub fn setArchived(self: *Writer, archived: bool) MetaMutationError!void {
        self.flush_mutex.lock();
        defer self.flush_mutex.unlock();
        _ = try self.mutateMetaLocked(.{ .set_archived = archived });
    }

    pub fn writeAutoTitle(self: *Writer, auto_title: []const u8) MetaMutationError!bool {
        return self.writeAutoTitleIfUnaborted(auto_title, null);
    }

    pub fn writeAutoTitleIfUnaborted(self: *Writer, auto_title: []const u8, abort: ?*const AbortSignal) MetaMutationError!bool {
        if (auto_title.len == 0) return error.InvalidCustomTitle;
        try validateCustomTitle(auto_title);
        self.flush_mutex.lock();
        defer self.flush_mutex.unlock();
        if (abort) |sig| if (sig.isAborted()) return false;
        return self.mutateMetaLocked(.{ .set_auto_title_if_not_custom = auto_title });
    }

    pub fn hasExistingTitle(self: *Writer) bool {
        self.flush_mutex.lock();
        defer self.flush_mutex.unlock();
        const bytes = readMetaBytes(self.dir, self.allocator) catch return false;
        defer self.allocator.free(bytes);
        const persisted = extractPersistedMetaFields(bytes, self.allocator) catch return false;
        defer persisted.deinit(self.allocator);
        return persisted.custom_title.len > 0 or persisted.auto_title.len > 0;
    }

    pub const PersistedTitles = struct {
        custom_title: []u8,
        auto_title: []u8,
        title_guess: []u8,

        pub fn deinit(self: PersistedTitles, allocator: std.mem.Allocator) void {
            allocator.free(self.custom_title);
            allocator.free(self.auto_title);
            allocator.free(self.title_guess);
        }
    };

    pub fn readPersistedTitles(self: *Writer, allocator: std.mem.Allocator) error{OutOfMemory}!?PersistedTitles {
        self.flush_mutex.lock();
        defer self.flush_mutex.unlock();
        return self.readPersistedTitlesLocked(allocator);
    }

    fn readPersistedTitlesLocked(self: *Writer, allocator: std.mem.Allocator) error{OutOfMemory}!?PersistedTitles {
        const bytes = readMetaBytes(self.dir, allocator) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        defer allocator.free(bytes);
        const repaired = if (std.unicode.utf8ValidateSlice(bytes)) null else try utf8.repairInvalidUtf8(allocator, bytes);
        defer if (repaired) |owned| allocator.free(owned);
        var parsed = std.json.parseFromSlice(std.json.Value, allocator, repaired orelse bytes, .{ .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        defer parsed.deinit();
        if (parsed.value != .object) return null;
        const obj = parsed.value.object;
        const custom_src = if (obj.get("custom_title")) |v| (if (v == .string) v.string else "") else "";
        const auto_src = if (obj.get("auto_title")) |v| (if (v == .string) v.string else "") else "";
        const guess_src = if (obj.get("title_guess")) |v| (if (v == .string) v.string else "") else "";
        const custom = try allocator.dupe(u8, custom_src);
        errdefer allocator.free(custom);
        const auto_t = try allocator.dupe(u8, auto_src);
        errdefer allocator.free(auto_t);
        const guess = try allocator.dupe(u8, guess_src);
        return .{
            .custom_title = custom,
            .auto_title = auto_t,
            .title_guess = guess,
        };
    }

    fn mutateMetaLocked(self: *Writer, patch: MetaPatch) MetaMutationError!bool {
        if (!self.session_lock.isHeldFor(self.dir)) return error.LockBusy;
        var lock_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const lock_path = std.fmt.bufPrint(&lock_buf, "{s}/transcript.jsonl", .{self.dir}) catch return error.PathTooLong;
        var lock = file_lock.acquire(lock_path, .{}) catch |err| return mapFileLockError(err);
        defer lock.release();
        return applyMetaPatchUnderLocks(self.allocator, self.dir, patch, self.model, self.writer_product);
    }

    fn writeAllFd(fd: pfs.Fd, bytes: []const u8) !void {
        if (@import("builtin").is_test) if (testing_hooks.write) |hook| return hook(fd, bytes);
        var written: usize = 0;
        while (written < bytes.len) {
            const n = pfs.write(fd, bytes[written..]);
            if (n <= 0) return errnoWriteError();
            written += @intCast(n);
        }
    }
};

pub const MetaFields = struct {
    model: []const u8,
    message_count: usize,
    title_guess: []const u8,
    compact_boundary: usize,
    compact_summary: ?[]const u8,

    pub fn eql(a: MetaFields, b: MetaFields) bool {
        return std.mem.eql(u8, a.model, b.model) and
            a.message_count == b.message_count and
            titlesEql(a.title_guess, b.title_guess) and
            a.compact_boundary == b.compact_boundary and
            optionalBytesEql(a.compact_summary, b.compact_summary);
    }

    fn deinit(self: MetaFields, allocator: std.mem.Allocator) void {
        allocator.free(self.model);
        allocator.free(self.title_guess);
        if (self.compact_summary) |summary| allocator.free(summary);
    }
};

fn optionalBytesEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

pub fn metaFields(model: []const u8, conversation: *const Conversation) MetaFields {
    return .{
        .model = model,
        .message_count = conversation.messages.items.len,
        .title_guess = titleGuess(conversation.messages.items),
        .compact_boundary = conversation.compact_boundary,
        .compact_summary = conversation.compact_summary,
    };
}

fn titleGuess(messages: []const msg_mod.Message) []const u8 {
    for (messages) |m| if (messageTitle(m)) |title| return title;
    // 纯图会话兜底:整个扫描找不到任何 user text(--image 允许空 prompt)才落
    // "[image]" 标签——首条是图、后续消息有 text 时,text 仍然胜出(不因图占位
    // 而永远锁死 /resume 列表标题)。
    for (messages) |m| if (hasUserImage(m)) return IMAGE_TITLE;
    return "";
}

const TITLE_MAX_BYTES: usize = 80;
const IMAGE_TITLE = "[image]";
const SKILL_INVOCATION_LEAD = "{\"type\":\"metask.skill-invocation/v1\",";

fn messageTitle(m: msg_mod.Message) ?[]const u8 {
    if (m.role != .user or m.origin == .host) return null;
    for (m.blocks) |b| if (b == .text) {
        if (host_injection_meter.isHostInjectedText(b.text) or context_blocks.isRendered(b.text)) continue;
        if (std.mem.startsWith(u8, b.text, SKILL_INVOCATION_LEAD)) return b.text;
        const title = utf8.pagePrefix(b.text, TITLE_MAX_BYTES);
        return if (title.len > 0) title else null;
    };
    return null;
}

fn hasUserImage(m: msg_mod.Message) bool {
    if (m.role != .user) return false;
    for (m.blocks) |b| if (b == .image) return true;
    return false;
}

const TitleBuffer = [4 * TITLE_MAX_BYTES]u8;

fn displayTitle(source: []const u8, buf: *TitleBuffer) []const u8 {
    if (!std.mem.startsWith(u8, source, SKILL_INVOCATION_LEAD)) return source;
    return skillInvocationTitle(source, buf) orelse utf8.pagePrefix(source, TITLE_MAX_BYTES);
}

fn titlesEql(a: []const u8, b: []const u8) bool {
    var a_buf: TitleBuffer = undefined;
    var b_buf: TitleBuffer = undefined;
    return std.mem.eql(u8, displayTitle(a, &a_buf), displayTitle(b, &b_buf));
}

const BoundedBytes = struct {
    bytes: [2 * TITLE_MAX_BYTES]u8 = undefined,
    len: usize = 0,
    total: usize = 0,
    special: bool = false,

    fn put(self: *BoundedBytes, piece: []const u8) void {
        const n = @min(piece.len, self.bytes.len - self.len);
        @memcpy(self.bytes[self.len..][0..n], piece[0..n]);
        self.len += n;
        self.total += piece.len;
        if (std.mem.indexOfAny(u8, piece, " \t\n\"'\\") != null) self.special = true;
    }

    fn slice(self: *const BoundedBytes) []const u8 {
        return self.bytes[0..self.len];
    }
};

fn readJsonString(scanner: *std.json.Scanner, value: *BoundedBytes) bool {
    value.* = .{};
    while (true) {
        switch (scanner.next() catch return false) {
            .partial_string => |piece| value.put(piece),
            .partial_string_escaped_1 => |piece| value.put(&piece),
            .partial_string_escaped_2 => |piece| value.put(&piece),
            .partial_string_escaped_3 => |piece| value.put(&piece),
            .partial_string_escaped_4 => |piece| value.put(&piece),
            .string => |piece| {
                value.put(piece);
                return true;
            },
            else => return false,
        }
    }
}

fn appendArgument(line: *BoundedBytes, value: *const BoundedBytes) void {
    line.put(" ");
    if (value.total > 0 and !value.special) return line.put(value.slice());
    var quoted_buf: [6 * 2 * TITLE_MAX_BYTES + 2]u8 = undefined;
    var quoted: std.Io.Writer = .fixed(&quoted_buf);
    std.json.Stringify.encodeJsonString(value.slice(), .{}, &quoted) catch return;
    line.put(quoted.buffered());
}

fn skillInvocationTitle(record: []const u8, buf: *TitleBuffer) ?[]const u8 {
    var nesting_buf: [512]u8 = undefined;
    var nesting = std.heap.FixedBufferAllocator.init(&nesting_buf);
    var scanner = std.json.Scanner.initCompleteInput(nesting.allocator(), record);
    defer scanner.deinit();
    if ((scanner.next() catch return null) != .object_begin) return null;
    var name: BoundedBytes = .{};
    var args: BoundedBytes = .{};
    var value: BoundedBytes = .{};
    var named = false;
    var saw_args = false;
    while (true) {
        const key = switch (scanner.next() catch return null) {
            .object_end => break,
            .string => |key| key,
            else => return null,
        };
        if (std.mem.eql(u8, key, "invocation_name")) {
            if (named or !readJsonString(&scanner, &name)) return null;
            named = true;
        } else if (std.mem.eql(u8, key, "arguments")) {
            if (saw_args or (scanner.next() catch return null) != .object_begin) return null;
            saw_args = true;
            while (true) {
                const argument_key = switch (scanner.next() catch return null) {
                    .object_end => break,
                    .string => |argument_key| argument_key,
                    else => return null,
                };
                if (!std.mem.eql(u8, argument_key, "values")) {
                    scanner.skipValue() catch return null;
                    continue;
                }
                if ((scanner.next() catch return null) != .array_begin) return null;
                while ((scanner.peekNextTokenType() catch return null) != .array_end) {
                    if (!readJsonString(&scanner, &value)) return null;
                    appendArgument(&args, &value);
                }
                _ = scanner.next() catch return null;
            }
        } else scanner.skipValue() catch return null;
    }
    if (!named or (scanner.next() catch return null) != .end_of_document) return null;
    var line: BoundedBytes = .{};
    line.put("/");
    line.put(name.slice());
    line.put(args.slice());
    return utf8.pagePrefix(printableTitle(line.slice(), buf), TITLE_MAX_BYTES);
}

fn readJsonStringAlloc(allocator: std.mem.Allocator, scanner: *std.json.Scanner, limit: usize) error{OutOfMemory}!?[]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    while (true) {
        const tok = scanner.next() catch return null;
        const piece: []const u8 = switch (tok) {
            .partial_string => |s| s,
            .partial_string_escaped_1 => |*s| s[0..1],
            .partial_string_escaped_2 => |*s| s[0..2],
            .partial_string_escaped_3 => |*s| s[0..3],
            .partial_string_escaped_4 => |*s| s[0..4],
            .string => |s| {
                const remain = limit -| out.items.len;
                const take = @min(s.len, remain);
                if (take > 0) try out.appendSlice(allocator, s[0..take]);
                return try out.toOwnedSlice(allocator);
            },
            else => return null,
        };
        const remain = limit -| out.items.len;
        const take = @min(piece.len, remain);
        if (take > 0) try out.appendSlice(allocator, piece[0..take]);
    }
}

fn expandSkillInvocationExcerpt(allocator: std.mem.Allocator, record: []const u8, max_bytes: usize) error{OutOfMemory}!?[]u8 {
    var scanner = std.json.Scanner.initCompleteInput(allocator, record);
    defer scanner.deinit();
    if ((scanner.next() catch return null) != .object_begin) return null;

    var inv_name: ?[]u8 = null;
    defer if (inv_name) |n| allocator.free(n);
    var args_buf = std.ArrayList(u8).empty;
    defer args_buf.deinit(allocator);
    const scratch_cap = max_bytes + 64;
    var seen_args = false;

    while (true) {
        const key_tok = nextJsonToken(&scanner, allocator) catch return null;
        defer freeJsonToken(allocator, key_tok);
        if (key_tok == .object_end) break;
        const key = tokenAsString(key_tok) orelse return null;

        if (std.mem.eql(u8, key, "invocation_name")) {
            if (inv_name != null) return null;
            const name = (try readJsonStringAlloc(allocator, &scanner, scratch_cap)) orelse return null;
            if (name.len == 0) {
                allocator.free(name);
                return null;
            }
            inv_name = name;
        } else if (std.mem.eql(u8, key, "arguments")) {
            if (seen_args or (scanner.next() catch return null) != .object_begin) return null;
            seen_args = true;
            while (true) {
                const arg_key_tok = nextJsonToken(&scanner, allocator) catch return null;
                defer freeJsonToken(allocator, arg_key_tok);
                if (arg_key_tok == .object_end) break;
                const arg_key = tokenAsString(arg_key_tok) orelse return null;
                if (!std.mem.eql(u8, arg_key, "values")) {
                    scanner.skipValue() catch return null;
                    continue;
                }
                if ((scanner.next() catch return null) != .array_begin) return null;
                while ((scanner.peekNextTokenType() catch return null) != .array_end) {
                    const val = (try readJsonStringAlloc(allocator, &scanner, scratch_cap)) orelse return null;
                    defer allocator.free(val);
                    if (args_buf.items.len < scratch_cap) {
                        try args_buf.append(allocator, ' ');
                        const needs_quote = val.len == 0 or std.mem.indexOfAny(u8, val, " \t\n\"'\\") != null;
                        if (!needs_quote) {
                            try args_buf.appendSlice(allocator, val);
                        } else {
                            var aw: std.Io.Writer.Allocating = .init(allocator);
                            defer aw.deinit();
                            std.json.Stringify.encodeJsonString(val, .{}, &aw.writer) catch return error.OutOfMemory;
                            try args_buf.appendSlice(allocator, aw.written());
                        }
                    }
                }
                _ = scanner.next() catch return null;
            }
        } else {
            scanner.skipValue() catch return null;
        }
    }
    const name_slice = inv_name orelse return null;
    if ((scanner.next() catch return null) != .end_of_document) return null;

    var out = std.ArrayList(u8).empty;
    defer out.deinit(allocator);
    try out.append(allocator, '/');
    try out.appendSlice(allocator, name_slice);
    try out.appendSlice(allocator, args_buf.items);
    const prefix = utf8.pagePrefix(out.items, max_bytes);
    if (prefix.len == 0) return null;
    return try allocator.dupe(u8, prefix);
}

pub fn firstUserPromptExcerpt(
    allocator: std.mem.Allocator,
    messages: []const msg_mod.Message,
    max_bytes: usize,
) error{OutOfMemory}!?[]u8 {
    if (max_bytes == 0) return null;
    for (messages) |m| {
        if (m.role != .user or m.origin == .host) continue;
        for (m.blocks) |b| {
            if (b != .text) continue;
            if (host_injection_meter.isHostInjectedText(b.text) or context_blocks.isRendered(b.text)) continue;
            if (std.mem.startsWith(u8, b.text, SKILL_INVOCATION_LEAD)) {
                if (try expandSkillInvocationExcerpt(allocator, b.text, max_bytes)) |expanded| {
                    return expanded;
                }
                continue;
            }
            const trimmed = std.mem.trim(u8, b.text, " \t\r\n");
            if (trimmed.len == 0) continue;
            const prefix = utf8.pagePrefix(trimmed, max_bytes);
            if (prefix.len > 0) return try allocator.dupe(u8, prefix);
        }
    }
    return null;
}

pub fn firstAssistantTextExcerpt(
    allocator: std.mem.Allocator,
    messages: []const msg_mod.Message,
    max_bytes: usize,
) error{OutOfMemory}!?[]u8 {
    if (max_bytes == 0) return null;
    for (messages) |m| {
        if (m.role != .assistant) continue;
        for (m.blocks) |b| {
            if (b != .text) continue;
            const trimmed = std.mem.trim(u8, b.text, " \t\r\n");
            if (trimmed.len == 0) continue;
            const prefix = utf8.pagePrefix(trimmed, max_bytes);
            if (prefix.len > 0) return try allocator.dupe(u8, prefix);
        }
    }
    return null;
}

fn printableTitle(text: []const u8, buf: *TitleBuffer) []const u8 {
    const replacement = "\u{FFFD}";
    var len: usize = 0;
    var i: usize = 0;
    while (i < text.len and len <= TITLE_MAX_BYTES) {
        const width = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        const codepoint: ?u21 = if (width == 0 or i + width > text.len) null else std.unicode.utf8Decode(text[i..][0..width]) catch null;
        const step: usize = if (codepoint != null) width else 1;
        defer i += step;
        if (codepoint) |cp| {
            if (cp == '\r' and i + 1 < text.len and text[i + 1] == '\n') continue;
            const control = (cp < 0x20 and cp != '\n' and cp != '\t') or (cp >= 0x7f and cp < 0xa0);
            if (!control) {
                @memcpy(buf[len..][0..width], text[i..][0..width]);
                len += width;
                continue;
            }
        }
        @memcpy(buf[len..][0..replacement.len], replacement);
        len += replacement.len;
    }
    return buf[0..len];
}

const MetaPersistence = struct {
    creator_product: []const u8 = "",
    created_at_ms: i64 = 0,
    auto_title: []const u8 = "",
    custom_title: []const u8 = "",
    archived: bool = false,
    custom_title_updated_at_ns: i128 = 0,
    auto_title_updated_at_ns: i128 = 0,
    archived_updated_at_ns: i128 = 0,

    fn deinit(self: MetaPersistence, allocator: std.mem.Allocator) void {
        if (self.creator_product.len > 0) allocator.free(self.creator_product);
        if (self.auto_title.len > 0) allocator.free(self.auto_title);
        if (self.custom_title.len > 0) allocator.free(self.custom_title);
    }
};

fn parsePositiveNsField(obj: std.json.ObjectMap, key: []const u8) i128 {
    const v = obj.get(key) orelse return 0;
    if (v != .integer or v.integer <= 0) return 0;
    return v.integer;
}

fn extractPersistedMetaFields(bytes: []const u8, allocator: std.mem.Allocator) error{OutOfMemory}!MetaPersistence {
    const repaired = if (std.unicode.utf8ValidateSlice(bytes)) null else try utf8.repairInvalidUtf8(allocator, bytes);
    defer if (repaired) |owned| allocator.free(owned);
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, repaired orelse bytes, .{ .allocate = .alloc_always }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => .{},
    };
    defer parsed.deinit();
    if (parsed.value != .object) return .{};
    const obj = parsed.value.object;
    const raw_creator = if (obj.get("creator_product")) |v| (if (v == .string and v.string.len > 0) v.string else "") else "";
    const raw_writer = if (obj.get("writer_product")) |v| (if (v == .string and v.string.len > 0) v.string else "") else "";
    const creator_src = if (raw_creator.len > 0) raw_creator else raw_writer;
    const creator = if (creator_src.len > 0) try allocator.dupe(u8, creator_src) else "";
    errdefer if (creator.len > 0) allocator.free(creator);
    const auto_src = if (obj.get("auto_title")) |v| (if (v == .string) v.string else "") else "";
    const auto_title = if (auto_src.len > 0) try allocator.dupe(u8, auto_src) else "";
    errdefer if (auto_title.len > 0) allocator.free(auto_title);
    const custom_src = if (obj.get("custom_title")) |v| (if (v == .string) v.string else "") else "";
    const custom_title = if (custom_src.len > 0) try allocator.dupe(u8, custom_src) else "";
    errdefer if (custom_title.len > 0) allocator.free(custom_title);
    const created_at_ms: i64 = blk: {
        const v = obj.get("created_at_ms") orelse break :blk 0;
        if (v != .integer or v.integer <= 0) break :blk 0;
        break :blk std.math.cast(i64, v.integer) orelse 0;
    };
    const archived: bool = if (obj.get("archived")) |v| (if (v == .bool) v.bool else false) else false;
    return .{
        .creator_product = creator,
        .created_at_ms = created_at_ms,
        .auto_title = auto_title,
        .custom_title = custom_title,
        .archived = archived,
        .custom_title_updated_at_ns = parsePositiveNsField(obj, "custom_title_updated_at_ns"),
        .auto_title_updated_at_ns = parsePositiveNsField(obj, "auto_title_updated_at_ns"),
        .archived_updated_at_ns = parsePositiveNsField(obj, "archived_updated_at_ns"),
    };
}

fn resolveCreatedAtMs(existing_ms: i64, dir: []const u8, has_existing_meta: bool, fallback_ns: i128) i64 {
    if (existing_ms > 0) return existing_ms;
    if (has_existing_meta) {
        if (createdAtMsFromSessionId(std.fs.path.basename(dir))) |from_id| return from_id;
    }
    const ms = @divFloor(fallback_ns, std.time.ns_per_ms);
    if (ms <= 0) return 0;
    return std.math.cast(i64, ms) orelse 0;
}

fn renderMeta(
    w: *std.Io.Writer,
    fields: MetaFields,
    last_modified_ns: i128,
    writer_product: []const u8,
    kernel_ver: []const u8,
    persistence: MetaPersistence,
    preserved_extras: ?[]const u8,
) !void {
    const product = if (writer_product.len > 0) writer_product else DEFAULT_WRITER_PRODUCT;
    const creator = if (persistence.creator_product.len > 0) persistence.creator_product else product;
    const effective_kernel = if (kernel_ver.len > 0) kernel_ver else KERNEL_VERSION;
    try w.print("{{\"format_version\":{d},\"writer_product\":", .{FORMAT_VERSION});
    try util_json.writeJsonString(w, product);
    try w.writeAll(",\"creator_product\":");
    try util_json.writeJsonString(w, creator);
    try w.writeAll(",\"kernel_version\":");
    try util_json.writeJsonString(w, effective_kernel);
    try w.writeAll(",\"model\":");
    try util_json.writeJsonString(w, fields.model);
    try w.print(",\"created_at_ms\":{d},\"last_modified_ns\":{d},\"message_count\":{d},\"title_guess\":", .{
        persistence.created_at_ms,
        last_modified_ns,
        fields.message_count,
    });
    var title_buf: TitleBuffer = undefined;
    try util_json.writeJsonString(w, displayTitle(fields.title_guess, &title_buf));
    if (persistence.auto_title.len > 0) {
        try w.writeAll(",\"auto_title\":");
        try util_json.writeJsonString(w, persistence.auto_title);
    }
    try w.writeAll(",\"custom_title\":");
    try util_json.writeJsonString(w, persistence.custom_title);
    if (persistence.custom_title_updated_at_ns > 0) {
        try w.print(",\"custom_title_updated_at_ns\":{d}", .{persistence.custom_title_updated_at_ns});
    }
    if (persistence.auto_title_updated_at_ns > 0) {
        try w.print(",\"auto_title_updated_at_ns\":{d}", .{persistence.auto_title_updated_at_ns});
    }
    try w.print(",\"archived\":{s}", .{if (persistence.archived) "true" else "false"});
    if (persistence.archived_updated_at_ns > 0) {
        try w.print(",\"archived_updated_at_ns\":{d}", .{persistence.archived_updated_at_ns});
    }
    try w.print(",\"compact_boundary\":{d},\"compact_summary\":", .{fields.compact_boundary});
    if (fields.compact_summary) |summary| {
        try util_json.writeJsonString(w, summary);
    } else {
        try w.writeAll("null");
    }
    if (preserved_extras) |extras| {
        if (extras.len > 0) {
            try w.writeAll(",");
            try w.writeAll(extras);
        }
    }
    try w.writeAll("}\n");
}

fn prepareMetaBytes(
    allocator: std.mem.Allocator,
    dir: []const u8,
    fields: MetaFields,
    writer_product: []const u8,
    allow_truncated_restore: bool,
) ![]u8 {
    const existing_meta = readMetaBytes(dir, allocator) catch |err| switch (err) {
        error.NotFound => null,
        error.OutOfMemory => return error.OutOfMemory,
        error.MetaTooLarge => return error.MetaTooLarge,
        error.OpenFailed => return error.OpenFailed,
        error.ReadFailed => return error.ReadFailed,
        else => return error.ReadFailed,
    };
    defer if (existing_meta) |bytes| allocator.free(bytes);
    if (existing_meta) |bytes| {
        if (allow_truncated_restore) {
            try checkRestorableMetaBytes(bytes, allocator);
        } else {
            try checkWritableMetaBytes(bytes, allocator);
        }
    }
    const preserved_extras = if (existing_meta) |bytes|
        extractMetaExtrasJson(bytes, allocator) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        }
    else
        null;
    defer if (preserved_extras) |bytes| allocator.free(bytes);

    var persistence = if (existing_meta) |bytes|
        try extractPersistedMetaFields(bytes, allocator)
    else
        MetaPersistence{};
    defer persistence.deinit(allocator);

    const now_ns = util_time.nowWallNs();
    persistence.created_at_ms = resolveCreatedAtMs(persistence.created_at_ms, dir, existing_meta != null, now_ns);

    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    try renderMeta(&aw.writer, fields, now_ns, writer_product, KERNEL_VERSION, persistence, preserved_extras);
    if (aw.written().len > MAX_META_BYTES) return error.MetaTooLarge;
    return aw.toOwnedSlice();
}

fn openSessionFile(path: [*:0]const u8) pfs.Fd {
    return pfs.openReadShared(path);
}

fn writePreparedMetaFile(dir: []const u8, bytes: []const u8) !void {
    try stageMetaFile(dir, bytes);
    errdefer discardStagedMeta(dir);
    try installStagedMeta(dir);
}

const StagedMetaPath = struct {
    buf: [std.fs.max_path_bytes + 1]u8 = undefined,

    fn z(self: *StagedMetaPath, dir: []const u8) error{NoSpaceLeft}![*:0]const u8 {
        return (try std.fmt.bufPrintZ(&self.buf, "{s}/meta.json.tmp", .{dir})).ptr;
    }
};

fn failureOf(result: anyerror!void) ?anyerror {
    result catch |err| return err;
    return null;
}

fn stageMetaFile(dir: []const u8, bytes: []const u8) !void {
    if (bytes.len > MAX_META_BYTES) return error.MetaTooLarge;
    var staged: StagedMetaPath = .{};
    const tpath = try staged.z(dir);
    const stops_at: ?MetaStep = if (@import("builtin").is_test) testing_hooks.meta_stops_at else null;
    if (stops_at == .create) return error.NoSpace;
    const tfd = pfs.open(tpath, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
    if (tfd < 0) return errnoOpenError();
    if (comptime @import("builtin").is_test) if (testing_hooks.while_writing_meta) |hook| hook();
    errdefer pfs.unlinkPath(tpath) catch {};

    var write_err: ?anyerror = null;
    var written: usize = 0;
    while (written < bytes.len) {
        const n = pfs.write(tfd, if (stops_at == .write) bytes[0 .. bytes.len / 2] else bytes[written..]);
        if (stops_at == .write) {
            write_err = error.NoSpace;
            break;
        }
        if (n <= 0) {
            write_err = errnoWriteError();
            break;
        }
        written += @intCast(n);
    }
    if (write_err == null) pfs.fsyncChecked(tfd) catch {
        write_err = errnoSyncError();
    };
    pfs.close(tfd);
    if (write_err) |err| return err;
}

fn installStagedMeta(dir: []const u8) !void {
    if (@import("builtin").is_test and testing_hooks.meta_stops_at == .rename) return error.AccessDenied;
    var staged: StagedMetaPath = .{};
    const tpath = try staged.z(dir);
    var fpath_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const fpath = try std.fmt.bufPrintZ(&fpath_buf, "{s}/meta.json", .{dir});
    if (pfs.renameReplace(tpath, fpath.ptr) != 0) return errnoRenameError();
}

fn discardStagedMeta(dir: []const u8) void {
    var staged: StagedMetaPath = .{};
    pfs.unlinkPath(staged.z(dir) catch return) catch {};
}

fn startsWithVersion(lines: []const u8, earlier: content_id.Version) bool {
    const len = std.math.cast(usize, earlier.transcript_bytes) orelse return false;
    if (len > lines.len or (len != 0 and lines[len - 1] != '\n')) return false;
    return std.mem.eql(u8, &earlier.transcript, &content_id.transcriptDigest(lines[0..len]));
}

pub const Inspected = union(enum) {
    absent,
    present: Present,

    pub const Present = struct {
        conversation: Conversation,
        complete: bool,
        meta: ?MetaFields,
        saved: SavedVersion,
        records_since: ?usize,
        never_saved: bool,
    };

    pub fn deinit(self: *Inspected, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .absent => {},
            .present => |*present| {
                present.conversation.deinit();
                if (present.meta) |meta| meta.deinit(allocator);
            },
        }
        self.* = .absent;
    }
};

pub const CatchUp = struct {
    write: Write,
    drops_torn_record: bool = false,
    on_disk: content_id.Transcript = .{},

    pub const Write = union(enum) {
        nothing,
        initial,
        meta,
        append: usize,
        rewrite,
    };
};

pub const RunSaves = struct {
    writer: *Writer,
    stopped: bool = false,

    const LOCK_WAIT_MS: i64 = 300;

    pub fn hook(self: *RunSaves) run_save.Hook {
        return .{ .ctx = self, .saveFn = save };
    }

    fn save(raw: *anyopaque, conversation: *const Conversation, point: run_save.Point) void {
        const self: *RunSaves = @ptrCast(@alignCast(raw));
        if (self.stopped) return;
        switch (point) {
            .before_request => if (self.writer.owesImage(conversation)) return,
            .request_accepted => if (!self.writer.owesImage(conversation)) return,
            .before_tools => {},
        }
        switch (self.writer.flushDuringRun(conversation, LOCK_WAIT_MS)) {
            .written, .nothing_new => {},
            .lock_busy => log.info("transcript", "the session file is in use; this save is left to the next one", .{}),
            .failed => self.stopped = true,
        }
    }
};

pub const Claim = struct {
    allocator: std.mem.Allocator,
    dir: []const u8,
    lock: file_lock.Lock,
    writer_product: []const u8 = DEFAULT_WRITER_PRODUCT,

    pub fn setWriterProduct(self: *Claim, product: []const u8) void {
        self.writer_product = if (product.len > 0) product else DEFAULT_WRITER_PRODUCT;
    }

    pub fn acquire(allocator: std.mem.Allocator, session_dir: []const u8) !Claim {
        return acquireWith(allocator, session_dir, .{});
    }

    pub fn acquireToOpen(allocator: std.mem.Allocator, session_dir: []const u8) !Claim {
        return acquireWith(allocator, session_dir, .outlasts_leftover);
    }

    fn acquireWith(allocator: std.mem.Allocator, session_dir: []const u8, options: file_lock.Options) !Claim {
        try checkRestorableFormat(session_dir, allocator);
        const dir = try allocator.dupe(u8, session_dir);
        errdefer allocator.free(dir);
        try util_fs.mkdirParents(dir);
        var lock_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const lock_path = try std.fmt.bufPrint(&lock_buf, "{s}/transcript.jsonl", .{dir});
        const lock = try file_lock.acquire(lock_path, options);
        return .{ .allocator = allocator, .dir = dir, .lock = lock };
    }

    pub fn release(self: *Claim) void {
        self.lock.release();
        self.allocator.free(self.dir);
        self.dir = &.{};
    }

    pub fn inspect(self: *const Claim, allocator: std.mem.Allocator) !Inspected {
        return self.inspectSince(allocator, .none);
    }

    pub fn inspectSince(self: *const Claim, allocator: std.mem.Allocator, since: ContentId) !Inspected {
        try checkRestorableFormat(self.dir, allocator);
        var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "{s}/transcript.jsonl\x00", .{self.dir});
        const fd = openSessionFile(@ptrCast(path.ptr));
        if (fd < 0) {
            if (pfs.lastErrnoIs(.NOENT)) return .absent;
            return error.OpenFailed;
        }
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(allocator);
        {
            defer _ = pfs.close(fd);
            if (pfs.fileInfo(fd)) |info| {
                if (info.is_regular and info.size > MAX_TRANSCRIPT_BYTES) {
                    logTranscriptTooLarge(self.dir, info.size);
                    return error.TranscriptTooLarge;
                }
            } else |_| {}
            var buf: [4096]u8 = undefined;
            while (true) {
                const n = try readChunk(fd, &buf);
                if (n == 0) break;
                if (bytes.items.len > MAX_TRANSCRIPT_BYTES - n) {
                    logTranscriptTooLarge(self.dir, @as(u64, bytes.items.len) + @as(u64, n));
                    return error.TranscriptTooLarge;
                }
                try bytes.appendSlice(allocator, buf[0..n]);
            }
        }
        const complete_len = if (std.mem.lastIndexOfScalar(u8, bytes.items, '\n')) |idx| idx + 1 else 0;
        var conversation = Conversation.init(allocator);
        errdefer conversation.deinit();
        var staged: std.ArrayList(msg_mod.Message) = .empty;
        defer staged.deinit(allocator);
        errdefer for (staged.items) |m| m.deinit(allocator);
        var lines = std.mem.splitScalar(u8, bytes.items[0..complete_len], '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            if (line.len > MAX_TRANSCRIPT_LINE_BYTES) return error.TranscriptLineTooLarge;
            if (!std.unicode.utf8ValidateSlice(line)) return error.UnparsableRecord;
            const parsed = parseMessageLine(line, allocator) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.UnparsableRecord,
            };
            staged.append(allocator, parsed) catch |err| {
                parsed.deinit(allocator);
                return err;
            };
        }
        try conversation.appendAllOwned(staged.items);
        staged.clearRetainingCapacity();
        const meta = try self.inspectMeta(allocator);
        errdefer if (meta) |fields| fields.deinit(allocator);
        _ = loadCompactStateFromMeta(&conversation, self.dir, allocator, .in_memory) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => false,
        };
        const complete_lines = bytes.items[0..complete_len];
        return .{ .present = .{
            .conversation = conversation,
            .complete = complete_len == bytes.items.len,
            .meta = meta,
            .saved = .of(.of(complete_lines), &conversation),
            .records_since = recordsSince(complete_lines, &conversation, since),
            .never_saved = self.neverSaved(),
        } };
    }

    fn neverSaved(self: *const Claim) bool {
        for ([_][]const u8{ "meta.json", "meta.json.corrupt", "transcript.jsonl.corrupt" }) |name| {
            var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
            const path = std.fmt.bufPrintZ(&path_buf, "{s}/{s}", .{ self.dir, name }) catch return false;
            if (pfs.presence(path.ptr) != .absent) return false;
        }
        return true;
    }

    fn recordsSince(complete_lines: []const u8, conversation: *const Conversation, since: ContentId) ?usize {
        const asked = switch (since) {
            .none => return null,
            .version => |known| known,
        };
        if (!startsWithVersion(complete_lines, asked)) return null;
        const start: usize = @intCast(asked.transcript_bytes);
        if (!std.mem.eql(u8, &asked.compaction, &content_id.compactionDigest(conversation.compact_boundary, conversation.compact_summary))) return null;
        var count: usize = 0;
        var lines = std.mem.splitScalar(u8, complete_lines[start..], '\n');
        while (lines.next()) |line| count += @intFromBool(line.len != 0);
        return count;
    }

    pub fn catchUp(self: *Claim, plan: CatchUp, model: []const u8, conversation: *const Conversation) !SavedVersion {
        if (plan.drops_torn_record and plan.write != .rewrite and plan.write != .initial) {
            const original = try self.readTranscript();
            defer self.allocator.free(original);
            const complete = std.math.cast(usize, plan.on_disk.bytes) orelse return error.TranscriptTooLarge;
            if (original.len < complete) return error.ReadFailed;
            try replaceTranscriptFile(self.dir, original, original[0..complete]);
        }
        return switch (plan.write) {
            .nothing => .of(plan.on_disk, conversation),
            .meta => written: {
                try self.writeMeta(model, conversation);
                break :written .of(plan.on_disk, conversation);
            },
            .append => |on_disk| self.appendAfter(model, conversation, on_disk, plan.on_disk),
            .initial => self.writeWhole(model, conversation),
            .rewrite => rewritten: {
                const original = try self.readTranscript();
                defer self.allocator.free(original);
                try backUpTranscript(self.dir, original);
                break :rewritten self.writeWhole(model, conversation);
            },
        };
    }

    fn readTranscript(self: *const Claim) ![]u8 {
        var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "{s}/transcript.jsonl\x00", .{self.dir});
        const fd = openSessionFile(@ptrCast(path.ptr));
        if (fd < 0) return errnoOpenError();
        defer _ = pfs.close(fd);
        if (pfs.fileInfo(fd)) |info| {
            if (info.is_regular and info.size > MAX_TRANSCRIPT_BYTES) {
                logTranscriptTooLarge(self.dir, info.size);
                return error.TranscriptTooLarge;
            }
        } else |_| {}
        var bytes: std.ArrayList(u8) = .empty;
        errdefer bytes.deinit(self.allocator);
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = try readChunk(fd, &buf);
            if (n == 0) return bytes.toOwnedSlice(self.allocator);
            if (bytes.items.len > MAX_TRANSCRIPT_BYTES - n) {
                logTranscriptTooLarge(self.dir, @as(u64, bytes.items.len) + @as(u64, n));
                return error.TranscriptTooLarge;
            }
            try bytes.appendSlice(self.allocator, buf[0..n]);
        }
    }

    fn inspectMeta(self: *const Claim, allocator: std.mem.Allocator) !?MetaFields {
        const bytes = readMetaBytes(self.dir, allocator) catch |err| switch (err) {
            error.NotFound => return null,
            error.OutOfMemory => return error.OutOfMemory,
            error.MetaTooLarge => return error.MetaTooLarge,
            error.OpenFailed => return error.OpenFailed,
            error.ReadFailed => return error.ReadFailed,
            else => return error.ReadFailed,
        };
        defer allocator.free(bytes);
        try checkRestorableMetaBytes(bytes, allocator);
        const repaired: ?[]u8 = if (std.unicode.utf8ValidateSlice(bytes)) null else try utf8.repairInvalidUtf8(allocator, bytes);
        defer if (repaired) |r| allocator.free(r);
        var parsed = std.json.parseFromSlice(std.json.Value, allocator, repaired orelse bytes, .{}) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => null,
        };
        defer parsed.deinit();
        if (parsed.value != .object) return null;
        const object = parsed.value.object;
        const model = object.get("model") orelse return null;
        const message_count = object.get("message_count") orelse return null;
        const title_guess = object.get("title_guess") orelse return null;
        const compact_boundary = object.get("compact_boundary") orelse return null;
        const compact_summary = object.get("compact_summary") orelse return null;
        if (model != .string or title_guess != .string or message_count != .integer or compact_boundary != .integer) return null;
        if (compact_summary != .string and compact_summary != .null) return null;
        const count = std.math.cast(usize, message_count.integer) orelse return null;
        const boundary = std.math.cast(usize, compact_boundary.integer) orelse return null;
        const model_owned = try allocator.dupe(u8, model.string);
        errdefer allocator.free(model_owned);
        const title_owned = try allocator.dupe(u8, title_guess.string);
        errdefer allocator.free(title_owned);
        const summary_owned: ?[]u8 = if (compact_summary == .string) try allocator.dupe(u8, compact_summary.string) else null;
        return .{
            .model = model_owned,
            .message_count = count,
            .title_guess = title_owned,
            .compact_boundary = boundary,
            .compact_summary = summary_owned,
        };
    }

    pub fn writeInitial(self: *Claim, model: []const u8, conversation: *const Conversation) !void {
        _ = try self.writeWhole(model, conversation);
    }

    fn writeWhole(self: *Claim, model: []const u8, conversation: *const Conversation) !SavedVersion {
        const prepared_meta = try prepareMetaBytes(self.allocator, self.dir, metaFields(model, conversation), self.writer_product, true);
        defer self.allocator.free(prepared_meta);
        var writer: Writer = .{ .allocator = self.allocator, .dir = self.dir, .model = model };
        try writer.rewriteAll(conversation);
        try writePreparedMetaFile(self.dir, prepared_meta);
        return .of(writer.digest.?, conversation);
    }

    pub fn appendMissing(self: *Claim, model: []const u8, conversation: *const Conversation, on_disk: usize) !void {
        _ = try self.appendAfter(model, conversation, on_disk, .{});
    }

    fn appendAfter(self: *Claim, model: []const u8, conversation: *const Conversation, on_disk: usize, digest: content_id.Transcript) !SavedVersion {
        const prepared_meta = try prepareMetaBytes(self.allocator, self.dir, metaFields(model, conversation), self.writer_product, true);
        defer self.allocator.free(prepared_meta);
        var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "{s}/transcript.jsonl\x00", .{self.dir});
        const fd = pfs.open(@ptrCast(path.ptr), .{ .ACCMODE = .WRONLY, .APPEND = true }, @as(std.c.mode_t, 0));
        if (fd < 0) return errnoOpenError();
        defer _ = pfs.close(fd);
        const original = (pfs.fileInfo(fd) catch return error.WriteFailed).size;
        var writer: Writer = .{ .allocator = self.allocator, .dir = self.dir, .model = model, .fd = fd, .digest = digest };
        appendRecords(&writer, conversation.messages.items[on_disk..]) catch |err| {
            pfs.setSize(fd, original) catch {};
            pfs.fsync(fd);
            return err;
        };
        try writePreparedMetaFile(self.dir, prepared_meta);
        return .of(writer.digest.?, conversation);
    }

    fn appendRecords(writer: *Writer, messages: []const msg_mod.Message) !void {
        for (messages) |*m| try writer.writeMessage(m);
        pfs.fsyncChecked(writer.fd) catch return errnoSyncError();
    }

    pub fn writeMeta(self: *Claim, model: []const u8, conversation: *const Conversation) !void {
        const prepared_meta = try prepareMetaBytes(self.allocator, self.dir, metaFields(model, conversation), self.writer_product, true);
        defer self.allocator.free(prepared_meta);
        try writePreparedMetaFile(self.dir, prepared_meta);
    }
};

fn roleStr(r: types.MessageRole) []const u8 {
    return switch (r) {
        .user => "user",
        .assistant => "assistant",
    };
}

// nowNs 下沉到 util/time.zig（这里用的是 wall clock REALTIME）

/// 读一块 transcript/meta 字节。负值是 I/O 错误,不是 EOF:当 EOF 处理会把一个
/// 被截断的前缀当作完整历史"成功"恢复(PR #46 review B)。其中 EINTR 直接重试——
/// SIGINT/SIGWINCH 处理器未设 SA_RESTART,/resume 读文件期间一次 Ctrl+C 或终端
/// resize 就会打断 read,这不该让恢复失败(review F5);其它错误才是 ReadFailed。
fn readChunk(fd: c_int, buf: []u8) error{ReadFailed}!usize {
    while (true) {
        const n = pfs.read(fd, buf);
        if (n >= 0) return @intCast(n);
        if (comptime @import("builtin").os.tag != .windows) {
            if (std.c._errno().* == @intFromEnum(std.c.E.INTR)) continue;
        }
        return error.ReadFailed;
    }
}

/// Persist a recovered transcript before handing it to the caller. Keeping
/// this repair in the same transaction as load prevents the next append from
/// reintroducing the malformed legacy record.
fn replaceTranscriptFile(session_dir: []const u8, original: []const u8, repaired: []const u8) !void {
    try backUpTranscript(session_dir, original);
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/transcript.jsonl\x00", .{session_dir});
    // Never truncate the live transcript in place. A crash during recovery
    // must leave either the old complete file or the new complete file, so a
    // subsequent `/resume` can retry the same repair from the `.corrupt`
    // backup instead of inheriting a second partial transcript.
    var repair_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const repair_path = try std.fmt.bufPrint(&repair_buf, "{s}/transcript.jsonl.repair.tmp\x00", .{session_dir});
    try writeDurableFile(repair_path, repaired);
    errdefer pfs.unlinkPath(@ptrCast(repair_path.ptr)) catch {};
    if (pfs.renameReplace(@ptrCast(repair_path.ptr), @ptrCast(path.ptr)) != 0) return error.RenameFailed;
}

fn backUpTranscript(session_dir: []const u8, original: []const u8) !void {
    var backup_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const backup_path = try std.fmt.bufPrint(&backup_buf, "{s}/transcript.jsonl.corrupt\x00", .{session_dir});
    var backup_tmp_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const backup_tmp = try std.fmt.bufPrint(&backup_tmp_buf, "{s}/transcript.jsonl.corrupt.tmp\x00", .{session_dir});
    try writeDurableFile(backup_tmp, original);
    errdefer pfs.unlinkPath(@ptrCast(backup_tmp.ptr)) catch {};
    if (pfs.renameReplace(@ptrCast(backup_tmp.ptr), @ptrCast(backup_path.ptr)) != 0) return error.RenameFailed;
}

fn replaceMetaFile(session_dir: []const u8, original: []const u8, repaired: []const u8) !void {
    var backup_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const backup_path = try std.fmt.bufPrint(&backup_buf, "{s}/meta.json.corrupt\x00", .{session_dir});
    var backup_tmp_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const backup_tmp = try std.fmt.bufPrint(&backup_tmp_buf, "{s}/meta.json.corrupt.tmp\x00", .{session_dir});
    try writeDurableFile(backup_tmp, original);
    errdefer pfs.unlinkPath(@ptrCast(backup_tmp.ptr)) catch {};
    if (pfs.renameReplace(@ptrCast(backup_tmp.ptr), @ptrCast(backup_path.ptr)) != 0) return error.RenameFailed;
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/meta.json\x00", .{session_dir});
    var repair_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const repair_path = try std.fmt.bufPrint(&repair_buf, "{s}/meta.json.repair.tmp\x00", .{session_dir});
    try writeDurableFile(repair_path, repaired);
    errdefer pfs.unlinkPath(@ptrCast(repair_path.ptr)) catch {};
    if (pfs.renameReplace(@ptrCast(repair_path.ptr), @ptrCast(path.ptr)) != 0) return error.RenameFailed;
}

fn writeDurableFile(path: []const u8, bytes: []const u8) !void {
    const fd = pfs.open(@ptrCast(path.ptr), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return errnoOpenError();
    errdefer pfs.unlinkPath(@ptrCast(path.ptr)) catch {};
    var close_needed = true;
    defer {
        if (close_needed) _ = pfs.close(fd);
    }
    try Writer.writeAllFd(fd, bytes);
    pfs.fsyncChecked(fd) catch return errnoSyncError();
    _ = pfs.close(fd);
    close_needed = false;
}

const MAX_IMPORTED_STRING_BYTES: usize = 16 * 1024 * 1024;

fn longestBlockString(block: msg_mod.Block) usize {
    return switch (block) {
        .text, .thinking, .unknown => |s| s.len,
        .tool_use => |u| @max(u.input.len, @max(u.id.len, u.name.len)),
        .tool_result => |r| @max(r.content.len, r.tool_use_id.len),
        .image => |i| @max(i.data.len, i.media_type.len),
        .reasoning_item => |r| @max(r.json.len, r.model.len),
    };
}

pub fn ensureLoadable(gpa: std.mem.Allocator, messages: []const msg_mod.Message) error{ SessionTooLarge, OutOfMemory }!void {
    var total: usize = 0;
    for (messages) |*m| {
        for (m.blocks) |block| if (longestBlockString(block) > MAX_IMPORTED_STRING_BYTES) return error.SessionTooLarge;
        var record: std.Io.Writer.Allocating = .init(gpa);
        defer record.deinit();
        Writer.renderMessageJson(&record.writer, m) catch return error.OutOfMemory;
        const line_len = record.written().len;
        if (line_len > MAX_TRANSCRIPT_LINE_BYTES) return error.SessionTooLarge;
        total += line_len + 1;
        if (total > MAX_TRANSCRIPT_BYTES) return error.SessionTooLarge;
    }
}

// ============================================================================
// 加载器：从 transcript.jsonl 重建 Conversation
// ============================================================================

/// 从 session 目录加载 transcript，把所有 message append 到 conversation。
/// 失败则 conversation 保持调用前状态。
pub fn loadTranscript(conversation: *Conversation, session_dir: []const u8, allocator: std.mem.Allocator) !void {
    _ = try loadTranscriptImpl(conversation, session_dir, allocator, .in_memory, .{});
}

pub fn loadTranscriptToOpen(conversation: *Conversation, session_dir: []const u8, allocator: std.mem.Allocator) !void {
    _ = try loadTranscriptImpl(conversation, session_dir, allocator, .in_memory, .outlasts_leftover);
}

pub fn viewTranscript(conversation: *Conversation, session_dir: []const u8, allocator: std.mem.Allocator) !ContentId {
    return (try loadTranscriptImpl(conversation, session_dir, allocator, .in_memory, .outlasts_leftover)).as_found.content;
}

pub const Repairs = enum { now, deferred };

pub const SavedVersion = struct {
    digest: content_id.Transcript,
    content: ContentId,

    pub const absent: SavedVersion = .{ .digest = .{}, .content = .none };

    pub fn of(digest: content_id.Transcript, conversation: *const Conversation) SavedVersion {
        return .{ .digest = digest, .content = digest.with(conversation.compact_boundary, conversation.compact_summary) };
    }
};

pub const Opened = struct {
    as_found: SavedVersion,
    saved: SavedVersion,
    needs_repair: bool,
};

pub fn openTranscript(
    conversation: *Conversation,
    session_dir: []const u8,
    allocator: std.mem.Allocator,
    held: *const session_lock.SessionLock,
    repairs: Repairs,
) !Opened {
    if (!held.isHeldFor(session_dir)) return error.SessionLockFailed;
    return loadTranscriptImpl(conversation, session_dir, allocator, switch (repairs) {
        .now => .on_disk,
        .deferred => .noted,
    }, .outlasts_leftover);
}

pub fn repairTranscript(session_dir: []const u8, allocator: std.mem.Allocator, held: *const session_lock.SessionLock) !SavedVersion {
    var conversation = Conversation.init(allocator);
    defer conversation.deinit();
    if (!held.isHeldFor(session_dir)) return error.SessionLockFailed;
    return (try loadTranscriptImpl(&conversation, session_dir, allocator, .on_disk, .{})).saved;
}

pub const PreparedImport = struct {
    message_count: usize,
    repaired_bytes: ?[]u8,
};

fn appendRepairedLine(
    repaired_file: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    parse_bytes: []const u8,
    copied_until: *usize,
    record_start: usize,
    nl: usize,
    repaired_line: []const u8,
) !void {
    if (repaired_line.len > MAX_TRANSCRIPT_LINE_BYTES) return error.TranscriptLineTooLarge;
    const prefix = parse_bytes[copied_until.*..record_start];
    if (prefix.len > MAX_TRANSCRIPT_BYTES - repaired_file.items.len or
        repaired_line.len > MAX_TRANSCRIPT_BYTES - repaired_file.items.len - prefix.len)
    {
        return error.TranscriptTooLarge;
    }
    try repaired_file.appendSlice(allocator, prefix);
    try repaired_file.appendSlice(allocator, repaired_line);
    copied_until.* = nl;
}

fn finishRepairedFile(
    repaired_file: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    parse_bytes: []const u8,
    copied_until: usize,
) !void {
    const suffix = parse_bytes[copied_until..];
    if (suffix.len > MAX_TRANSCRIPT_BYTES - repaired_file.items.len) return error.TranscriptTooLarge;
    try repaired_file.appendSlice(allocator, suffix);
}

pub fn prepareTranscriptImport(bytes: []const u8, allocator: std.mem.Allocator) !PreparedImport {
    if (bytes.len > MAX_TRANSCRIPT_BYTES) return error.TranscriptTooLarge;

    var complete_len = bytes.len;
    if (bytes.len > 0 and bytes[bytes.len - 1] != '\n') {
        complete_len = if (std.mem.lastIndexOfScalar(u8, bytes, '\n')) |idx| idx + 1 else 0;
    }
    const parse_bytes = bytes[0..complete_len];
    const tail_dropped = parse_bytes.len != bytes.len;

    var line_start: usize = 0;
    var message_count: usize = 0;
    var repaired_file: std.ArrayList(u8) = .empty;
    defer repaired_file.deinit(allocator);
    var copied_until: usize = 0;

    while (line_start < parse_bytes.len) {
        const record_start = line_start;
        const nl = std.mem.indexOfScalarPos(u8, parse_bytes, record_start, '\n') orelse parse_bytes.len;
        const line = parse_bytes[record_start..nl];
        line_start = nl + 1;
        if (line.len == 0) continue;
        if (line.len > MAX_TRANSCRIPT_LINE_BYTES) return error.TranscriptLineTooLarge;

        var repaired_line: ?[]u8 = null;
        defer if (repaired_line) |owned| allocator.free(owned);
        const parsed: msg_mod.Message = parseMessageLine(line, allocator) catch |raw_err| blk: {
            if (raw_err == error.OutOfMemory or raw_err == error.WithdrawnDocumentBlock) return raw_err;
            const candidate = try utf8.repairInvalidUtf8(allocator, line);
            repaired_line = candidate;
            break :blk parseMessageLine(candidate, allocator) catch |err| {
                if (err == error.OutOfMemory or err == error.WithdrawnDocumentBlock) return err;
                return raw_err;
            };
        };
        parsed.deinit(allocator);
        if (repaired_line) |owned| {
            try appendRepairedLine(&repaired_file, allocator, parse_bytes, &copied_until, record_start, nl, owned);
        }
        message_count += 1;
    }

    if (copied_until != 0) {
        try finishRepairedFile(&repaired_file, allocator, parse_bytes, copied_until);
        return .{ .message_count = message_count, .repaired_bytes = try repaired_file.toOwnedSlice(allocator) };
    }
    if (tail_dropped) {
        return .{ .message_count = message_count, .repaired_bytes = try allocator.dupe(u8, parse_bytes) };
    }
    return .{ .message_count = message_count, .repaired_bytes = null };
}

pub fn loadTranscriptForResume(conversation: *Conversation, session_dir: []const u8, allocator: std.mem.Allocator, held: *const session_lock.SessionLock) !void {
    _ = try openTranscript(conversation, session_dir, allocator, held, .now);
}

const RepairPlace = enum { in_memory, noted, on_disk };

fn loadTranscriptImpl(conversation: *Conversation, session_dir: []const u8, allocator: std.mem.Allocator, repairs: RepairPlace, waits: file_lock.Options) !Opened {
    const persist_repairs = repairs != .in_memory;
    var meta_unreadable = false;
    const format_info = readFormatInfo(session_dir, allocator) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MetaTooLarge, error.OpenFailed, error.ReadFailed => blk: {
            if (persist_repairs) return err;
            meta_unreadable = true;
            break :blk FormatInfo{};
        },
        else => blk: {
            if (persist_repairs) {
                try checkWritableFormat(session_dir, allocator);
                return error.InvalidMeta;
            }
            meta_unreadable = true;
            break :blk FormatInfo{};
        },
    };
    defer format_info.deinit(allocator);
    if (persist_repairs and format_info.isFutureFormat()) return error.UnsupportedTranscriptFormat;

    var lock: ?file_lock.Lock = null;
    defer if (lock) |*held| held.release();
    if (persist_repairs or (!format_info.isFutureFormat() and !meta_unreadable)) {
        var pbuf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const lock_path = try std.fmt.bufPrint(&pbuf, "{s}/transcript.jsonl", .{session_dir});
        lock = file_lock.acquire(lock_path, waits) catch |err| switch (err) {
            error.AccessDenied, error.NoSpace => if (persist_repairs) return err else null,
            else => return err,
        };
    }
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/transcript.jsonl\x00", .{session_dir});
    const fd = openSessionFile(@ptrCast(path.ptr));
    if (fd < 0) return errnoOpenError();
    var source_open = true;
    defer {
        if (source_open) _ = pfs.close(fd);
    }

    if (pfs.fileInfo(fd)) |info| {
        if (info.is_regular and info.size > MAX_TRANSCRIPT_BYTES) {
            logTranscriptTooLarge(session_dir, info.size);
            return error.TranscriptTooLarge;
        }
    } else |_| {}

    var all = std.ArrayList(u8).empty;
    defer all.deinit(allocator);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = try readChunk(fd, &buf);
        if (n == 0) break;
        if (all.items.len > MAX_TRANSCRIPT_BYTES - @as(usize, @intCast(n))) {
            logTranscriptTooLarge(session_dir, @as(u64, all.items.len) + @as(u64, @intCast(n)));
            return error.TranscriptTooLarge;
        }
        try all.appendSlice(allocator, buf[0..@intCast(n)]);
    }

    var complete_len = all.items.len;
    if (all.items.len > 0 and all.items[all.items.len - 1] != '\n') {
        complete_len = if (std.mem.lastIndexOfScalar(u8, all.items, '\n')) |idx| idx + 1 else 0;
        const dropped = all.items.len - complete_len;
        log.warn("transcript", "discarding incomplete JSONL tail at byte {d} ({d} bytes)", .{ complete_len, dropped });
    }

    const original_bytes = all.items;
    const parse_bytes = all.items[0..complete_len];
    const tail_dropped = parse_bytes.len != original_bytes.len;

    var staged: std.ArrayList(msg_mod.Message) = .empty;
    defer staged.deinit(allocator);
    errdefer for (staged.items) |m| m.deinit(allocator);

    var line_start: usize = 0;
    var line_number: usize = 0;
    var repaired_file: std.ArrayList(u8) = .empty;
    defer repaired_file.deinit(allocator);
    var copied_until: usize = 0;
    while (line_start < parse_bytes.len) {
        const record_start = line_start;
        const nl = std.mem.indexOfScalarPos(u8, parse_bytes, record_start, '\n') orelse parse_bytes.len;
        const line = parse_bytes[record_start..nl];
        line_start = nl + 1;
        line_number += 1;
        if (line.len == 0) continue;
        if (line.len > MAX_TRANSCRIPT_LINE_BYTES) return error.TranscriptLineTooLarge;

        var repaired_line: ?[]u8 = null;
        defer if (repaired_line) |bytes| allocator.free(bytes);
        const parsed: msg_mod.Message = parseMessageLine(line, allocator) catch |raw_err| blk: {
            if (raw_err == error.OutOfMemory or raw_err == error.WithdrawnDocumentBlock) return raw_err;
            if (!persist_repairs and format_info.isFutureFormat() and raw_err == error.InvalidTranscript and isValidJsonObject(line, allocator)) {
                break :blk try makeUnknownFutureRecordMessage(line, allocator);
            }
            const candidate = try utf8.repairInvalidUtf8(allocator, line);
            repaired_line = candidate;
            break :blk parseMessageLine(candidate, allocator) catch |err| {
                if (err == error.OutOfMemory or err == error.WithdrawnDocumentBlock) return err;
                if (!persist_repairs and format_info.isFutureFormat() and err == error.InvalidTranscript and isValidJsonObject(candidate, allocator)) {
                    break :blk try makeUnknownFutureRecordMessage(candidate, allocator);
                }
                log.warn("transcript", "invalid JSONL record line {d} at byte {d}: {s}", .{ line_number, record_start, @errorName(raw_err) });
                return raw_err;
            };
        };
        {
            errdefer parsed.deinit(allocator);
            if (persist_repairs) {
                if (repaired_line) |bytes| {
                    try appendRepairedLine(&repaired_file, allocator, parse_bytes, &copied_until, record_start, nl, bytes);
                }
            }
            try staged.append(allocator, parsed);
        }
    }

    const as_found = content_id.Transcript.of(parse_bytes);
    var needs_repair = copied_until != 0 or tail_dropped;
    if (persist_repairs and copied_until != 0) try finishRepairedFile(&repaired_file, allocator, parse_bytes, copied_until);
    const repaired_bytes = if (copied_until != 0) repaired_file.items else parse_bytes;
    if (repairs == .on_disk and needs_repair) {
        _ = pfs.close(fd);
        source_open = false;
        try replaceTranscriptFile(session_dir, original_bytes, repaired_bytes);
    }
    try conversation.appendAllOwned(staged.items);
    staged.clearRetainingCapacity();

    if (loadCompactStateFromMeta(conversation, session_dir, allocator, repairs)) |meta_needs_repair| {
        needs_repair = needs_repair or meta_needs_repair;
    } else |err| log.warn("transcript", "compact state restore skipped: {s}", .{@errorName(err)});
    return .{
        .as_found = .of(as_found, conversation),
        .saved = .of(if (repairs == .on_disk and copied_until != 0) .of(repaired_bytes) else as_found, conversation),
        .needs_repair = needs_repair and repairs != .on_disk,
    };
}

fn makeUnknownFutureRecordMessage(raw_json: []const u8, allocator: std.mem.Allocator) error{OutOfMemory}!msg_mod.Message {
    const trimmed = std.mem.trim(u8, raw_json, " \t\r\n");
    const wrapped = try std.fmt.allocPrint(allocator, "{{\"type\":\"unknown_record\",\"record\":{s}}}", .{trimmed});
    errdefer allocator.free(wrapped);
    const blocks = try allocator.alloc(msg_mod.Block, 1);
    blocks[0] = .{ .unknown = wrapped };
    return .{
        .role = .assistant,
        .origin = .host,
        .blocks = blocks,
    };
}

fn loadCompactStateFromMeta(conversation: *Conversation, session_dir: []const u8, allocator: std.mem.Allocator, repairs: RepairPlace) !bool {
    const read = readMetaJsonWithSize(session_dir, allocator, repairs == .on_disk) catch |err| switch (err) {
        error.NotFound, error.OpenFailed => return false,
        else => return err,
    };
    var parsed = read.parsed;
    defer parsed.deinit();
    const saved = compactStateIn(&parsed.value.object);
    if (saved.boundary != 0 or saved.summary != null) try conversation.restoreCompactState(saved.boundary, saved.summary);
    return read.needs_repair;
}

const CompactState = struct { boundary: usize, summary: ?[]const u8 };

fn compactStateIn(meta: *const std.json.ObjectMap) CompactState {
    const boundary = meta.get("compact_boundary") orelse std.json.Value{ .integer = 0 };
    const summary = meta.get("compact_summary") orelse .null;
    return .{
        .boundary = if (boundary == .integer) std.math.cast(usize, boundary.integer) orelse 0 else 0,
        .summary = if (summary == .string) summary.string else null,
    };
}

pub fn parseMessageJson(json: []const u8, allocator: std.mem.Allocator) !msg_mod.Message {
    return parseMessageLine(json, allocator);
}

fn freeJsonToken(allocator: std.mem.Allocator, tok: std.json.Token) void {
    switch (tok) {
        .allocated_string => |s| allocator.free(s),
        .allocated_number => |s| allocator.free(s),
        else => {},
    }
}

fn tokenAsString(tok: std.json.Token) ?[]const u8 {
    return switch (tok) {
        .string => |s| s,
        .allocated_string => |s| s,
        else => null,
    };
}

fn scanRawValue(scanner: *std.json.Scanner) ![]const u8 {
    _ = try scanner.peekNextTokenType();
    const start = scanner.cursor;
    try scanner.skipValue();
    return scanner.input[start..scanner.cursor];
}

fn appendSingleLineJson(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, raw: []const u8) error{OutOfMemory}!void {
    var in_string = false;
    var escaped = false;
    for (raw) |c| {
        if (in_string) {
            try buf.append(allocator, c);
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_string = false;
            }
        } else {
            if (c == '\n' or c == '\r') continue;
            if (c == '"') in_string = true;
            try buf.append(allocator, c);
        }
    }
}

fn singleLineJsonAlloc(allocator: std.mem.Allocator, raw: []const u8) error{OutOfMemory}![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    try appendSingleLineJson(&buf, allocator, raw);
    return buf.toOwnedSlice(allocator);
}

fn appendExtraEntry(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, key_raw: []const u8, val_raw: []const u8) error{OutOfMemory}!void {
    if (buf.items.len > 0) try buf.append(allocator, ',');
    try appendSingleLineJson(buf, allocator, key_raw);
    try buf.append(allocator, ':');
    try appendSingleLineJson(buf, allocator, val_raw);
}

fn nextJsonToken(scanner: *std.json.Scanner, allocator: std.mem.Allocator) std.json.Scanner.AllocError!std.json.Token {
    return scanner.nextAllocMax(allocator, .alloc_if_needed, MAX_TRANSCRIPT_LINE_BYTES);
}

fn isValidJsonObject(line: []const u8, allocator: std.mem.Allocator) bool {
    var scanner = std.json.Scanner.initCompleteInput(allocator, line);
    defer scanner.deinit();
    const first = scanner.peekNextTokenType() catch return false;
    if (first != .object_begin) return false;
    scanner.skipValue() catch return false;
    const end = scanner.next() catch return false;
    return end == .end_of_document;
}

fn scanObjectKeyRawAndDecoded(scanner: *std.json.Scanner, allocator: std.mem.Allocator) !struct {
    key_raw: []const u8,
    tok: std.json.Token,
} {
    const start = scanner.cursor;
    const tok = try nextJsonToken(scanner, allocator);
    errdefer freeJsonToken(allocator, tok);
    if (tokenAsString(tok) == null) return error.InvalidTranscript;
    return .{ .key_raw = scanner.input[start..scanner.cursor], .tok = tok };
}

fn readRequiredStringToken(scanner: *std.json.Scanner, allocator: std.mem.Allocator) ![]u8 {
    const tok = try nextJsonToken(scanner, allocator);
    switch (tok) {
        .string => |s| return try allocator.dupe(u8, s),
        .allocated_string => |s| return s,
        else => {
            freeJsonToken(allocator, tok);
            return error.InvalidTranscript;
        },
    }
}

fn readBoolToken(scanner: *std.json.Scanner, allocator: std.mem.Allocator) !bool {
    const tok = try nextJsonToken(scanner, allocator);
    defer freeJsonToken(allocator, tok);
    return switch (tok) {
        .true => true,
        .false => false,
        else => error.InvalidTranscript,
    };
}

const ParsedBlock = struct {
    block: msg_mod.Block,
    extra_json: ?[]u8 = null,
};

fn parseBlockRaw(block_raw: []const u8, allocator: std.mem.Allocator) !ParsedBlock {
    var type_owned: ?[]u8 = null;
    defer if (type_owned) |t| allocator.free(t);
    {
        var scan1 = std.json.Scanner.initCompleteInput(allocator, block_raw);
        defer scan1.deinit();
        if ((try scan1.next()) != .object_begin) return error.InvalidTranscript;
        while (true) {
            const next_type = try scan1.peekNextTokenType();
            if (next_type == .object_end) {
                _ = try scan1.next();
                break;
            }
            if (next_type != .string) return error.InvalidTranscript;
            const key_tok = try nextJsonToken(&scan1, allocator);
            defer freeJsonToken(allocator, key_tok);
            const key = tokenAsString(key_tok) orelse return error.InvalidTranscript;
            if (std.mem.eql(u8, key, "type")) {
                const v = try readRequiredStringToken(&scan1, allocator);
                if (type_owned) |old| allocator.free(old);
                type_owned = v;
            } else {
                try scan1.skipValue();
            }
        }
        if ((try scan1.next()) != .end_of_document) return error.InvalidTranscript;
    }

    const type_str = type_owned orelse return error.InvalidTranscript;
    if (std.mem.eql(u8, type_str, "document")) return error.WithdrawnDocumentBlock;

    const maybe_tag = std.meta.stringToEnum(std.meta.Tag(msg_mod.Block), type_str);
    if (maybe_tag == null or maybe_tag.? == .unknown) {
        return .{ .block = .{ .unknown = try singleLineJsonAlloc(allocator, block_raw) } };
    }
    const tag = maybe_tag.?;

    var extra_buf = std.ArrayList(u8).empty;
    defer extra_buf.deinit(allocator);

    var s1: ?[]u8 = null;
    errdefer if (s1) |v| allocator.free(v);
    var s2: ?[]u8 = null;
    errdefer if (s2) |v| allocator.free(v);
    var s3: ?[]u8 = null;
    errdefer if (s3) |v| allocator.free(v);
    var b1: bool = false;
    var b2: bool = false;

    var scan2 = std.json.Scanner.initCompleteInput(allocator, block_raw);
    defer scan2.deinit();
    if ((try scan2.next()) != .object_begin) return error.InvalidTranscript;
    while (true) {
        const next_type = try scan2.peekNextTokenType();
        if (next_type == .object_end) {
            _ = try scan2.next();
            break;
        }
        if (next_type != .string) return error.InvalidTranscript;
        const kv = try scanObjectKeyRawAndDecoded(&scan2, allocator);
        defer freeJsonToken(allocator, kv.tok);
        const key = tokenAsString(kv.tok) orelse return error.InvalidTranscript;
        if (std.mem.eql(u8, key, "type")) {
            try scan2.skipValue();
            continue;
        }
        var known = false;
        switch (tag) {
            .text => {
                if (std.mem.eql(u8, key, "text")) {
                    const v = try readRequiredStringToken(&scan2, allocator);
                    if (s1) |old| allocator.free(old);
                    s1 = v;
                    known = true;
                }
            },
            .tool_use => {
                if (std.mem.eql(u8, key, "id")) {
                    const v = try readRequiredStringToken(&scan2, allocator);
                    if (s1) |old| allocator.free(old);
                    s1 = v;
                    known = true;
                } else if (std.mem.eql(u8, key, "name")) {
                    const v = try readRequiredStringToken(&scan2, allocator);
                    if (s2) |old| allocator.free(old);
                    s2 = v;
                    known = true;
                } else if (std.mem.eql(u8, key, "input")) {
                    const v = try readRequiredStringToken(&scan2, allocator);
                    if (s3) |old| allocator.free(old);
                    s3 = v;
                    known = true;
                }
            },
            .tool_result => {
                if (std.mem.eql(u8, key, "tool_use_id")) {
                    const v = try readRequiredStringToken(&scan2, allocator);
                    if (s1) |old| allocator.free(old);
                    s1 = v;
                    known = true;
                } else if (std.mem.eql(u8, key, "content")) {
                    const v = try readRequiredStringToken(&scan2, allocator);
                    if (s2) |old| allocator.free(old);
                    s2 = v;
                    known = true;
                } else if (std.mem.eql(u8, key, "is_error")) {
                    b1 = try readBoolToken(&scan2, allocator);
                    known = true;
                } else if (std.mem.eql(u8, key, "delivered")) {
                    b2 = try readBoolToken(&scan2, allocator);
                    known = true;
                }
            },
            .thinking => {
                if (std.mem.eql(u8, key, "thinking")) {
                    const v = try readRequiredStringToken(&scan2, allocator);
                    if (s1) |old| allocator.free(old);
                    s1 = v;
                    known = true;
                }
            },
            .image => {
                if (std.mem.eql(u8, key, "media_type")) {
                    const v = try readRequiredStringToken(&scan2, allocator);
                    if (s1) |old| allocator.free(old);
                    s1 = v;
                    known = true;
                } else if (std.mem.eql(u8, key, "data")) {
                    const v = try readRequiredStringToken(&scan2, allocator);
                    if (s2) |old| allocator.free(old);
                    s2 = v;
                    known = true;
                }
            },
            .reasoning_item => {
                if (std.mem.eql(u8, key, "model")) {
                    const v = try readRequiredStringToken(&scan2, allocator);
                    if (s1) |old| allocator.free(old);
                    s1 = v;
                    known = true;
                } else if (std.mem.eql(u8, key, "item")) {
                    const v = try readRequiredStringToken(&scan2, allocator);
                    if (s2) |old| allocator.free(old);
                    s2 = v;
                    known = true;
                }
            },
            .unknown => unreachable,
        }
        if (!known) {
            const val_raw = try scanRawValue(&scan2);
            try appendExtraEntry(&extra_buf, allocator, kv.key_raw, val_raw);
        }
    }

    const extra_owned: ?[]u8 = if (extra_buf.items.len > 0) try extra_buf.toOwnedSlice(allocator) else null;
    errdefer if (extra_owned) |e| allocator.free(e);

    const blk_val: msg_mod.Block = switch (tag) {
        .text => .{ .text = s1 orelse return error.InvalidTranscript },
        .tool_use => .{ .tool_use = .{
            .id = s1 orelse return error.InvalidTranscript,
            .name = s2 orelse return error.InvalidTranscript,
            .input = s3 orelse return error.InvalidTranscript,
        } },
        .tool_result => .{ .tool_result = .{
            .tool_use_id = s1 orelse return error.InvalidTranscript,
            .content = s2 orelse return error.InvalidTranscript,
            .is_error = b1,
            .delivered = b2,
        } },
        .thinking => .{ .thinking = s1 orelse return error.InvalidTranscript },
        .image => .{ .image = .{
            .media_type = s1 orelse return error.InvalidTranscript,
            .data = s2 orelse return error.InvalidTranscript,
        } },
        .reasoning_item => .{ .reasoning_item = .{
            .model = s1 orelse return error.InvalidTranscript,
            .json = s2 orelse return error.InvalidTranscript,
        } },
        .unknown => unreachable,
    };
    s1 = null;
    s2 = null;
    s3 = null;
    return .{ .block = blk_val, .extra_json = extra_owned };
}

pub fn parseMessageLine(line: []const u8, allocator: std.mem.Allocator) !msg_mod.Message {
    var scanner = std.json.Scanner.initCompleteInput(allocator, line);
    defer scanner.deinit();

    if ((try scanner.peekNextTokenType()) != .object_begin) return error.InvalidTranscript;
    _ = try scanner.next();

    var role: ?types.MessageRole = null;
    var msg_delivered: bool = false;
    var msg_origin: msg_mod.Message.Origin = .participant;
    var msg_unknown_origin: ?[]u8 = null;
    errdefer if (msg_unknown_origin) |s| allocator.free(s);

    var has_blocks = false;
    var blocks_list = std.ArrayList(msg_mod.Block).empty;
    errdefer {
        for (blocks_list.items) |b| b.deinit(allocator);
        blocks_list.deinit(allocator);
    }
    var block_extras_list = std.ArrayList(msg_mod.BlockExtra).empty;
    errdefer {
        for (block_extras_list.items) |be| allocator.free(be.extra_json);
        block_extras_list.deinit(allocator);
    }
    var msg_extra = std.ArrayList(u8).empty;
    defer msg_extra.deinit(allocator);

    while (true) {
        const next_type = try scanner.peekNextTokenType();
        if (next_type == .object_end) {
            _ = try scanner.next();
            break;
        }
        if (next_type != .string) return error.InvalidTranscript;
        const kv = try scanObjectKeyRawAndDecoded(&scanner, allocator);
        defer freeJsonToken(allocator, kv.tok);
        const key = tokenAsString(kv.tok) orelse return error.InvalidTranscript;

        if (std.mem.eql(u8, key, "role")) {
            const val_tok = try nextJsonToken(&scanner, allocator);
            defer freeJsonToken(allocator, val_tok);
            const rs = tokenAsString(val_tok) orelse return error.InvalidTranscript;
            if (std.mem.eql(u8, rs, "user")) {
                role = .user;
            } else if (std.mem.eql(u8, rs, "assistant")) {
                role = .assistant;
            } else {
                return error.InvalidTranscript;
            }
        } else if (std.mem.eql(u8, key, "delivered")) {
            msg_delivered = try readBoolToken(&scanner, allocator);
        } else if (std.mem.eql(u8, key, "origin")) {
            const val_tok = try nextJsonToken(&scanner, allocator);
            defer freeJsonToken(allocator, val_tok);
            const os = tokenAsString(val_tok) orelse return error.InvalidTranscript;
            if (std.meta.stringToEnum(msg_mod.Message.Origin, os)) |known_origin| {
                msg_origin = known_origin;
                if (msg_unknown_origin) |old| {
                    allocator.free(old);
                    msg_unknown_origin = null;
                }
            } else {
                const duped = try allocator.dupe(u8, os);
                if (msg_unknown_origin) |old| allocator.free(old);
                msg_unknown_origin = duped;
                msg_origin = .host;
            }
        } else if (std.mem.eql(u8, key, "blocks")) {
            if ((try scanner.peekNextTokenType()) != .array_begin) return error.InvalidTranscript;
            _ = try scanner.next();
            if (has_blocks) {
                for (blocks_list.items) |b| b.deinit(allocator);
                blocks_list.clearRetainingCapacity();
                for (block_extras_list.items) |be| allocator.free(be.extra_json);
                block_extras_list.clearRetainingCapacity();
            }
            has_blocks = true;
            var idx: usize = 0;
            while (true) {
                const elem_type = try scanner.peekNextTokenType();
                if (elem_type == .array_end) {
                    _ = try scanner.next();
                    break;
                }
                if (elem_type != .object_begin) return error.InvalidTranscript;
                const block_raw = try scanRawValue(&scanner);
                const parsed_blk = try parseBlockRaw(block_raw, allocator);
                errdefer {
                    parsed_blk.block.deinit(allocator);
                    if (parsed_blk.extra_json) |e| allocator.free(e);
                }
                try blocks_list.append(allocator, parsed_blk.block);
                if (parsed_blk.extra_json) |extra| {
                    errdefer allocator.free(extra);
                    try block_extras_list.append(allocator, .{ .block_index = idx, .extra_json = extra });
                }
                idx += 1;
            }
        } else {
            const val_raw = try scanRawValue(&scanner);
            try appendExtraEntry(&msg_extra, allocator, kv.key_raw, val_raw);
        }
    }
    if ((try scanner.next()) != .end_of_document) return error.InvalidTranscript;

    const final_role = role orelse return error.InvalidTranscript;
    if (!has_blocks) return error.InvalidTranscript;

    const blocks_owned = try blocks_list.toOwnedSlice(allocator);
    errdefer {
        for (blocks_owned) |b| b.deinit(allocator);
        allocator.free(blocks_owned);
    }
    const block_extras_owned: []const msg_mod.BlockExtra = if (block_extras_list.items.len > 0)
        try block_extras_list.toOwnedSlice(allocator)
    else
        &.{};
    errdefer if (block_extras_owned.len > 0) {
        for (block_extras_owned) |be| allocator.free(be.extra_json);
        allocator.free(block_extras_owned);
    };
    const extra_owned: []const u8 = if (msg_extra.items.len > 0)
        try msg_extra.toOwnedSlice(allocator)
    else
        "";

    return .{
        .role = final_role,
        .blocks = blocks_owned,
        .delivered = msg_delivered,
        .origin = msg_origin,
        .unknown_origin = msg_unknown_origin orelse "",
        .extra_json = extra_owned,
        .block_extras = block_extras_owned,
    };
}

// ============================================================================
// Session 列表：扫 `<state_root>/projects/<cwd_hash>/` 所有子目录读 meta.json
// ============================================================================

pub const SessionMeta = struct {
    format_version: u32 = FORMAT_VERSION,
    writer_product: []const u8 = "",
    creator_product: []const u8 = "",
    kernel_version: []const u8 = "",
    model: []const u8 = "",
    created_at_ms: i64 = 0,
    last_modified_ns: i128 = 0,
    message_count: usize = 0,
    title_guess: []const u8 = "",
    auto_title: []const u8 = "",
    custom_title: []const u8 = "",
    archived: bool = false,
    byte_size: u64 = 0,
    compact_boundary: usize = 0,
    compact_summary: ?[]const u8 = null,

    pub fn deinit(self: SessionMeta, allocator: std.mem.Allocator) void {
        if (self.writer_product.len > 0) allocator.free(self.writer_product);
        if (self.creator_product.len > 0) allocator.free(self.creator_product);
        if (self.kernel_version.len > 0) allocator.free(self.kernel_version);
        if (self.model.len > 0) allocator.free(self.model);
        if (self.title_guess.len > 0) allocator.free(self.title_guess);
        if (self.auto_title.len > 0) allocator.free(self.auto_title);
        if (self.custom_title.len > 0) allocator.free(self.custom_title);
        if (self.compact_summary) |summary| allocator.free(summary);
    }
};

pub const FolderSource = enum {
    recorded,
    metawork_automatic,
    unknown,
};

pub const SessionListEntry = struct {
    id: []const u8,
    path: []const u8,
    title: []const u8,
    last_modified_ns: i128,
    message_count: usize,
    model: []const u8,
    format_version: u32 = FORMAT_VERSION,
    writer_product: []const u8 = "",
    kernel_version: []const u8 = "",
    creator_product: []const u8 = "",
    title_guess: []const u8 = "",
    auto_title: []const u8 = "",
    custom_title: []const u8 = "",
    created_at_ms: i64 = 0,
    archived: bool = false,
    byte_size: u64 = 0,
    folder: ?[]const u8 = null,
    folder_source: FolderSource = .unknown,
    in_current_folder: bool = false,
    folder_hash: []const u8 = "",
};

const FolderAnnotation = struct {
    folder: ?[]const u8 = null,
    folder_source: FolderSource = .unknown,
    in_current_folder: bool = false,
    folder_hash: []const u8 = "",
    modified_after_ms: ?i64 = null,
    modified_before_ms: ?i64 = null,
};

fn appendProjectDirSessionsWith(
    allocator: std.mem.Allocator,
    seen_alloc: std.mem.Allocator,
    list: *std.ArrayList(SessionListEntry),
    seen_ids: *std.StringHashMapUnmanaged(void),
    project_dir: []const u8,
    deleted_markers_root: ?[]const u8,
    annotation: FolderAnnotation,
) error{ FolderUnreadable, OutOfMemory }!void {
    const root_path = try allocator.dupeZ(u8, project_dir);
    defer allocator.free(root_path);

    var it = pdir.open(@ptrCast(root_path.ptr)) orelse {
        if (isNotFoundErrno()) return;
        return error.FolderUnreadable;
    };
    defer pdir.close(&it);

    while (pdir.next(&it)) |ent| {
        const name = ent.name;
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        const parsed_id = SessionId.fromSlice(name) orelse continue;
        if (std.mem.eql(u8, &parsed_id.bytes, &SessionId.single.bytes)) continue;
        if (seen_ids.contains(name)) continue;
        if (deleted_markers_root) |markers_root| if (isSessionDeleted(markers_root, name)) continue;

        const full_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ project_dir, parsed_id.bytes[0..] });
        errdefer allocator.free(full_path);

        const meta = readSessionMeta(full_path, allocator) catch {
            allocator.free(full_path);
            continue;
        };
        var meta_owned = meta;
        errdefer meta_owned.deinit(allocator);

        const seen_key = try seen_alloc.dupe(u8, name);
        try seen_ids.put(seen_alloc, seen_key, {});

        if (annotation.modified_after_ms != null or annotation.modified_before_ms != null) {
            const mod_ms = @divFloor(meta_owned.last_modified_ns, std.time.ns_per_ms);
            if (annotation.modified_after_ms) |min_ms| {
                if (mod_ms < @as(i128, min_ms)) {
                    meta_owned.deinit(allocator);
                    allocator.free(full_path);
                    continue;
                }
            }
            if (annotation.modified_before_ms) |max_ms| {
                if (mod_ms > @as(i128, max_ms)) {
                    meta_owned.deinit(allocator);
                    allocator.free(full_path);
                    continue;
                }
            }
        }

        const effective_title_src = if (meta_owned.custom_title.len > 0)
            meta_owned.custom_title
        else if (meta_owned.auto_title.len > 0)
            meta_owned.auto_title
        else
            meta_owned.title_guess;
        const title_owned = try allocator.dupe(u8, effective_title_src);
        errdefer allocator.free(title_owned);

        const id_owned = try allocator.dupe(u8, name);
        errdefer allocator.free(id_owned);

        const folder_owned: ?[]const u8 = if (annotation.folder) |f| try allocator.dupe(u8, f) else null;
        errdefer if (folder_owned) |f| allocator.free(f);

        const folder_hash_owned: []const u8 = if (annotation.folder_hash.len > 0) try allocator.dupe(u8, annotation.folder_hash) else "";
        errdefer if (folder_hash_owned.len > 0) allocator.free(folder_hash_owned);

        if (meta_owned.compact_summary) |summary| {
            allocator.free(summary);
            meta_owned.compact_summary = null;
        }

        const entry: SessionListEntry = .{
            .id = id_owned,
            .path = full_path,
            .title = title_owned,
            .last_modified_ns = meta_owned.last_modified_ns,
            .message_count = meta_owned.message_count,
            .model = meta_owned.model,
            .format_version = meta_owned.format_version,
            .writer_product = meta_owned.writer_product,
            .kernel_version = meta_owned.kernel_version,
            .creator_product = meta_owned.creator_product,
            .title_guess = meta_owned.title_guess,
            .auto_title = meta_owned.auto_title,
            .custom_title = meta_owned.custom_title,
            .created_at_ms = meta_owned.created_at_ms,
            .archived = meta_owned.archived,
            .byte_size = meta_owned.byte_size,
            .folder = folder_owned,
            .folder_source = annotation.folder_source,
            .in_current_folder = annotation.in_current_folder,
            .folder_hash = folder_hash_owned,
        };
        try list.append(allocator, entry);
        meta_owned = .{};
    }
}

fn appendProjectDirSessions(
    allocator: std.mem.Allocator,
    seen_alloc: std.mem.Allocator,
    list: *std.ArrayList(SessionListEntry),
    seen_ids: *std.StringHashMapUnmanaged(void),
    project_dir: []const u8,
    deleted_markers_root: ?[]const u8,
) !void {
    appendProjectDirSessionsWith(allocator, seen_alloc, list, seen_ids, project_dir, deleted_markers_root, .{}) catch |err| switch (err) {
        error.FolderUnreadable => return,
        error.OutOfMemory => return error.OutOfMemory,
    };
}

fn appendProjectHashSessions(
    allocator: std.mem.Allocator,
    seen_alloc: std.mem.Allocator,
    list: *std.ArrayList(SessionListEntry),
    seen_ids: *std.StringHashMapUnmanaged(void),
    root: StateRoot,
    cwd_hash: []const u8,
    deleted_markers_root: ?[]const u8,
) !void {
    const project_dir = try projectDirForHash(allocator, root, cwd_hash);
    defer allocator.free(project_dir);
    try appendProjectDirSessions(allocator, seen_alloc, list, seen_ids, project_dir, deleted_markers_root);
}

pub fn listSessions(cwd: []const u8, state_root: StateRoot, allocator: std.mem.Allocator) ![]SessionListEntry {
    return listSessionsMerged(cwd, state_root, null, allocator);
}

pub fn listSessionsInProjectDir(project_dir: []const u8, allocator: std.mem.Allocator) ![]SessionListEntry {
    var seen_arena = std.heap.ArenaAllocator.init(allocator);
    defer seen_arena.deinit();
    var list = std.ArrayList(SessionListEntry).empty;
    errdefer {
        for (list.items) |e| freeSessionEntryFields(e, allocator);
        list.deinit(allocator);
    }
    var seen_ids: std.StringHashMapUnmanaged(void) = .empty;

    try appendProjectDirSessions(allocator, seen_arena.allocator(), &list, &seen_ids, project_dir, null);
    const out = try list.toOwnedSlice(allocator);
    std.sort.heap(SessionListEntry, out, {}, struct {
        fn lt(_: void, a: SessionListEntry, b: SessionListEntry) bool {
            return a.last_modified_ns > b.last_modified_ns;
        }
    }.lt);
    return out;
}

pub fn listSessionsMergedForHashes(
    hashes: CwdHashes,
    sessions_root: StateRoot,
    legacy_root: ?StateRoot,
    allocator: std.mem.Allocator,
) ![]SessionListEntry {
    var seen_arena = std.heap.ArenaAllocator.init(allocator);
    defer seen_arena.deinit();
    const seen_alloc = seen_arena.allocator();
    var list = std.ArrayList(SessionListEntry).empty;
    errdefer {
        for (list.items) |e| freeSessionEntryFields(e, allocator);
        list.deinit(allocator);
    }
    var seen_ids: std.StringHashMapUnmanaged(void) = .empty;

    try appendProjectHashSessions(allocator, seen_alloc, &list, &seen_ids, sessions_root, hashes.canonical[0..], null);
    for (hashes.legacySlice()) |legacy_hash| {
        try appendProjectHashSessions(allocator, seen_alloc, &list, &seen_ids, sessions_root, legacy_hash[0..], sessions_root.path);
    }
    if (legacy_root) |lr| {
        if (lr.path.len > 0 and !std.mem.eql(u8, lr.path, sessions_root.path)) {
            try appendProjectHashSessions(allocator, seen_alloc, &list, &seen_ids, lr, hashes.canonical[0..], sessions_root.path);
            for (hashes.legacySlice()) |legacy_hash| {
                try appendProjectHashSessions(allocator, seen_alloc, &list, &seen_ids, lr, legacy_hash[0..], sessions_root.path);
            }
        }
    }

    const out = try list.toOwnedSlice(allocator);
    std.sort.heap(SessionListEntry, out, {}, struct {
        fn lt(_: void, a: SessionListEntry, b: SessionListEntry) bool {
            return a.last_modified_ns > b.last_modified_ns;
        }
    }.lt);
    return out;
}

pub fn listSessionsMerged(
    cwd: []const u8,
    sessions_root: StateRoot,
    legacy_root: ?StateRoot,
    allocator: std.mem.Allocator,
) ![]SessionListEntry {
    const hashes = try sessionCwdHashes(allocator, cwd);
    return listSessionsMergedForHashes(hashes, sessions_root, legacy_root, allocator);
}

pub const AllFoldersOptions = struct {
    modified_after_ms: ?i64 = null,
    modified_before_ms: ?i64 = null,
    max_metawork_workspace_scan: usize = MAX_METAWORK_WORKSPACE_SCAN,
};

pub const AllFoldersResult = struct {
    sessions: []SessionListEntry,
    unreadable_folders: usize = 0,

    pub fn deinit(self: AllFoldersResult, allocator: std.mem.Allocator) void {
        freeSessionList(self.sessions, allocator);
    }
};

fn collectMetaWorkWorkspaceRoots(scratch: std.mem.Allocator) error{OutOfMemory}![]const []const u8 {
    var roots: std.ArrayList([]const u8) = .empty;
    const os_tag = @import("builtin").os.tag;
    if (os_tag == .macos) {
        if (ppaths.homeDir()) |home| {
            const trimmed = std.mem.trimEnd(u8, home, "/");
            if (trimmed.len > 0) {
                try roots.append(scratch, try std.fmt.allocPrint(scratch, "{s}/Library/Application Support/MetaWork/Data/workspaces", .{trimmed}));
            }
        }
    } else if (os_tag == .windows) {
        if (try ppaths.envOwned(scratch, "APPDATA")) |appdata| {
            const trimmed = std.mem.trimEnd(u8, appdata, "/\\");
            if (trimmed.len > 0) {
                try roots.append(scratch, try std.fmt.allocPrint(scratch, "{s}\\MetaWork\\Data\\workspaces", .{trimmed}));
            }
        } else if (ppaths.homeDir()) |home| {
            const trimmed = std.mem.trimEnd(u8, home, "/\\");
            if (trimmed.len > 0) {
                try roots.append(scratch, try std.fmt.allocPrint(scratch, "{s}\\AppData\\Roaming\\MetaWork\\Data\\workspaces", .{trimmed}));
            }
        }
    } else {
        if (try ppaths.envOwned(scratch, "XDG_CONFIG_HOME")) |xdg_cfg| {
            const trimmed = std.mem.trimEnd(u8, xdg_cfg, "/");
            if (trimmed.len > 0) {
                try roots.append(scratch, try std.fmt.allocPrint(scratch, "{s}/MetaWork/Data/workspaces", .{trimmed}));
            }
        } else if (ppaths.homeDir()) |home| {
            const trimmed = std.mem.trimEnd(u8, home, "/");
            if (trimmed.len > 0) {
                try roots.append(scratch, try std.fmt.allocPrint(scratch, "{s}/.config/MetaWork/Data/workspaces", .{trimmed}));
            }
        }
        if (try ppaths.envOwned(scratch, "XDG_DATA_HOME")) |xdg_data| {
            const trimmed = std.mem.trimEnd(u8, xdg_data, "/");
            if (trimmed.len > 0) {
                try roots.append(scratch, try std.fmt.allocPrint(scratch, "{s}/MetaWork/Data/workspaces", .{trimmed}));
            }
        } else if (ppaths.homeDir()) |home| {
            const trimmed = std.mem.trimEnd(u8, home, "/");
            if (trimmed.len > 0) {
                try roots.append(scratch, try std.fmt.allocPrint(scratch, "{s}/.local/share/MetaWork/Data/workspaces", .{trimmed}));
            }
        }
    }
    return roots.toOwnedSlice(scratch);
}

const MetaWorkWorkspaceIndex = struct {
    loaded: bool = false,
    scan_limit: usize = MAX_METAWORK_WORKSPACE_SCAN,
    by_hash: std.StringHashMapUnmanaged([]const u8) = .empty,

    fn lookup(
        self: *MetaWorkWorkspaceIndex,
        scratch: std.mem.Allocator,
        dir_hash: []const u8,
    ) error{OutOfMemory}!?[]const u8 {
        if (!self.loaded) {
            self.loaded = true;
            try self.populate(scratch);
        }
        return self.by_hash.get(dir_hash);
    }

    fn populate(self: *MetaWorkWorkspaceIndex, scratch: std.mem.Allocator) error{OutOfMemory}!void {
        if (self.scan_limit == 0) return;
        const roots = try collectMetaWorkWorkspaceRoots(scratch);
        const windows_style = @import("builtin").os.tag == .windows;
        const sep: []const u8 = if (windows_style) "\\" else "/";
        var scanned: usize = 0;

        for (roots) |raw_root| {
            if (scanned >= self.scan_limit) break;
            const raw_z = try scratch.dupeZ(u8, raw_root);
            var it = pdir.open(raw_z.ptr) orelse continue;
            defer pdir.close(&it);

            const canon_root = canonicalSessionCwd(scratch, raw_root) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidCwd => raw_root,
            };
            const raw_trimmed = std.mem.trimEnd(u8, raw_root, "/\\");
            const canon_trimmed = std.mem.trimEnd(u8, canon_root, "/\\");

            while (pdir.next(&it)) |ent| {
                const name = ent.name;
                if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
                if (std.mem.indexOfAny(u8, name, "/\\\x00") != null) continue;
                if (scanned >= self.scan_limit) break;
                scanned += 1;

                const canon_child = try std.fmt.allocPrint(scratch, "{s}/{s}", .{ canon_trimmed, name });
                const raw_child = try std.fmt.allocPrint(scratch, "{s}{s}{s}", .{ raw_trimmed, sep, name });
                const hashes = try sessionCwdHashesForStyle(scratch, raw_child, canon_child, windows_style);

                const canon_key = try scratch.dupe(u8, hashes.canonical[0..]);
                const gop = try self.by_hash.getOrPut(scratch, canon_key);
                if (!gop.found_existing) gop.value_ptr.* = canon_child;
                for (hashes.legacySlice()) |legacy_hash| {
                    const legacy_key = try scratch.dupe(u8, legacy_hash[0..]);
                    const leg_gop = try self.by_hash.getOrPut(scratch, legacy_key);
                    if (!leg_gop.found_existing) leg_gop.value_ptr.* = canon_child;
                }
            }
        }
    }
};

fn isSafeProjectDirName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    if (std.mem.eql(u8, name, ".migration-probe")) return false;
    if (std.mem.startsWith(u8, name, ".migrating-")) return false;
    if (std.mem.indexOfAny(u8, name, "/\\\x00") != null) return false;
    return true;
}

fn isCurrentFolderHash(hashes: CwdHashes, dir_hash: []const u8) bool {
    if (std.mem.eql(u8, &hashes.canonical, dir_hash)) return true;
    for (hashes.legacySlice()) |legacy| {
        if (std.mem.eql(u8, &legacy, dir_hash)) return true;
    }
    return false;
}

const ResolvedProjectFolder = struct {
    folder: ?[]const u8 = null,
    source: FolderSource = .unknown,
};

fn resolveProjectFolderInfo(
    scratch: std.mem.Allocator,
    primary_proj_dir: []const u8,
    fallback_proj_dir: ?[]const u8,
    dir_hash: []const u8,
    metawork_index: *MetaWorkWorkspaceIndex,
) error{OutOfMemory}!ResolvedProjectFolder {
    if (try readVerifiedFolderPath(scratch, primary_proj_dir, dir_hash)) |recorded| {
        return .{ .folder = recorded, .source = .recorded };
    }
    if (fallback_proj_dir) |fb| {
        if (try readVerifiedFolderPath(scratch, fb, dir_hash)) |recorded| {
            return .{ .folder = recorded, .source = .recorded };
        }
    }
    if (try metawork_index.lookup(scratch, dir_hash)) |auto_path| {
        return .{ .folder = auto_path, .source = .metawork_automatic };
    }
    return .{};
}

fn checkSessionsRootReadable(scratch: std.mem.Allocator, sessions_root: StateRoot) error{ RootUnreadable, OutOfMemory }!void {
    const root_z = try scratch.dupeZ(u8, sessions_root.path);
    const st = pfs.statNoFollow(root_z.ptr) catch |err| switch (err) {
        error.NotFound => return,
        error.Unavailable => return error.RootUnreadable,
    };
    if (st.kind != .directory and st.kind != .symlink) return error.RootUnreadable;
    var root_it = pdir.open(root_z.ptr) orelse {
        if (isNotFoundErrno()) return;
        return error.RootUnreadable;
    };
    pdir.close(&root_it);
}

const LegacyFolderAlias = struct {
    canonical_hash: []const u8,
    folder: ?[]const u8 = null,
    source: FolderSource = .unknown,
    in_current_folder: bool = false,
};

const DiscoveredProjectDir = struct {
    dir_hash: []const u8,
    proj_dir: []const u8,
    folder: ?[]const u8 = null,
    source: FolderSource = .unknown,
    canonical_hash: []const u8,
    is_legacy: bool = false,
    in_current_folder: bool = false,
};

fn registerLegacyAliasesForFolder(
    scratch: std.mem.Allocator,
    legacy_aliases: *std.StringHashMapUnmanaged(LegacyFolderAlias),
    folder: []const u8,
    source: FolderSource,
    in_current_folder: bool,
) error{OutOfMemory}![]const u8 {
    const windows_style = @import("builtin").os.tag == .windows or isWindowsStylePath(folder);
    const hashes = try sessionCwdHashesForStyle(scratch, folder, null, windows_style);
    const canon_hash = try scratch.dupe(u8, hashes.canonical[0..]);
    for (hashes.legacySlice()) |legacy_hash| {
        const key = try scratch.dupe(u8, legacy_hash[0..]);
        const gop = try legacy_aliases.getOrPut(scratch, key);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{
                .canonical_hash = canon_hash,
                .folder = folder,
                .source = source,
                .in_current_folder = in_current_folder,
            };
        } else if (in_current_folder) {
            gop.value_ptr.in_current_folder = true;
        }
    }
    return canon_hash;
}

pub fn listSessionsAllFolders(
    cwd: ?[]const u8,
    sessions_root: StateRoot,
    legacy_root: ?StateRoot,
    options: AllFoldersOptions,
    allocator: std.mem.Allocator,
) error{ RootUnreadable, OutOfMemory }!AllFoldersResult {
    var scratch_state = std.heap.ArenaAllocator.init(allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    try checkSessionsRootReadable(scratch, sessions_root);

    const current_hashes: ?CwdHashes = if (cwd) |c| try sessionCwdHashes(scratch, c) else null;

    var list = std.ArrayList(SessionListEntry).empty;
    errdefer {
        for (list.items) |e| freeSessionEntryFields(e, allocator);
        list.deinit(allocator);
    }
    var seen_ids: std.StringHashMapUnmanaged(void) = .empty;
    var legacy_aliases: std.StringHashMapUnmanaged(LegacyFolderAlias) = .empty;
    var metawork_index: MetaWorkWorkspaceIndex = .{ .scan_limit = options.max_metawork_workspace_scan };
    var unreadable_folders: usize = 0;

    if (current_hashes) |ch| {
        const cur_canon = try scratch.dupe(u8, ch.canonical[0..]);
        for (ch.legacySlice()) |legacy_hash| {
            const key = try scratch.dupe(u8, legacy_hash[0..]);
            try legacy_aliases.put(scratch, key, .{
                .canonical_hash = cur_canon,
                .in_current_folder = true,
            });
        }
    }

    const distinct_legacy: ?StateRoot = if (legacy_root) |lr|
        if (lr.path.len > 0 and !std.mem.eql(u8, lr.path, sessions_root.path)) lr else null
    else
        null;

    var shared_dirs: std.ArrayList(DiscoveredProjectDir) = .empty;
    const shared_projects = try std.fmt.allocPrintSentinel(scratch, "{s}/projects", .{sessions_root.path}, 0);
    if (pdir.open(shared_projects.ptr)) |opened| {
        var shared_it = opened;
        defer pdir.close(&shared_it);

        while (pdir.next(&shared_it)) |ent| {
            if (!isSafeProjectDirName(ent.name)) continue;
            const dir_hash = try scratch.dupe(u8, ent.name);
            const proj_dir = try projectDirForHash(scratch, sessions_root, dir_hash);
            const proj_z = try scratch.dupeZ(u8, proj_dir);
            const st = pfs.statNoFollow(proj_z.ptr) catch |err| switch (err) {
                error.NotFound => continue,
                error.Unavailable => {
                    unreadable_folders += 1;
                    continue;
                },
            };
            if (st.kind != .directory) continue;
            const legacy_proj_opt: ?[]const u8 = if (distinct_legacy) |lr|
                try projectDirForHash(scratch, lr, dir_hash)
            else
                null;
            const resolved = try resolveProjectFolderInfo(scratch, proj_dir, legacy_proj_opt, dir_hash, &metawork_index);
            const in_current = if (current_hashes) |ch| isCurrentFolderHash(ch, dir_hash) else false;
            var canonical_hash: []const u8 = dir_hash;
            var is_legacy = false;
            if (resolved.folder) |folder_path| {
                canonical_hash = try registerLegacyAliasesForFolder(scratch, &legacy_aliases, folder_path, resolved.source, in_current);
                is_legacy = !std.mem.eql(u8, dir_hash, canonical_hash);
            } else if (current_hashes) |ch| {
                if (in_current and !std.mem.eql(u8, dir_hash, ch.canonical[0..])) {
                    canonical_hash = try scratch.dupe(u8, ch.canonical[0..]);
                    is_legacy = true;
                }
            }
            try shared_dirs.append(scratch, .{
                .dir_hash = dir_hash,
                .proj_dir = proj_dir,
                .folder = resolved.folder,
                .source = resolved.source,
                .canonical_hash = canonical_hash,
                .is_legacy = is_legacy,
                .in_current_folder = in_current,
            });
        }
    } else if (!isNotFoundErrno()) {
        return error.RootUnreadable;
    }

    for (shared_dirs.items) |*item| {
        if (legacy_aliases.get(item.dir_hash)) |alias| {
            item.canonical_hash = alias.canonical_hash;
            item.is_legacy = true;
            if (alias.in_current_folder) item.in_current_folder = true;
            if (item.folder == null and alias.folder != null) {
                item.folder = alias.folder;
                item.source = alias.source;
            }
        }
    }

    for ([_]u8{ 0, 1, 2, 3, 4 }) |phase| {
        for (shared_dirs.items) |item| {
            const bucket: u8 = if (item.in_current_folder and !item.is_legacy)
                0
            else if (item.in_current_folder and item.is_legacy)
                1
            else if (!item.is_legacy and item.folder != null)
                2
            else if (!item.is_legacy)
                3
            else
                4;
            if (bucket != phase) continue;
            const markers_root: ?[]const u8 = if (bucket == 0 or bucket == 2) null else sessions_root.path;
            appendProjectDirSessionsWith(allocator, scratch, &list, &seen_ids, item.proj_dir, markers_root, .{
                .folder = item.folder,
                .folder_source = item.source,
                .in_current_folder = item.in_current_folder,
                .folder_hash = item.canonical_hash,
                .modified_after_ms = options.modified_after_ms,
                .modified_before_ms = options.modified_before_ms,
            }) catch |err| switch (err) {
                error.FolderUnreadable => unreadable_folders += 1,
                error.OutOfMemory => return error.OutOfMemory,
            };
        }
    }

    if (distinct_legacy) |lr| {
        var legacy_dirs: std.ArrayList(DiscoveredProjectDir) = .empty;
        const legacy_projects = try std.fmt.allocPrintSentinel(scratch, "{s}/projects", .{lr.path}, 0);
        if (pdir.open(legacy_projects.ptr)) |opened| {
            var legacy_it = opened;
            defer pdir.close(&legacy_it);
            while (pdir.next(&legacy_it)) |ent| {
                if (!isSafeProjectDirName(ent.name)) continue;
                const dir_hash = try scratch.dupe(u8, ent.name);
                const legacy_proj_dir = try projectDirForHash(scratch, lr, dir_hash);
                const legacy_proj_z = try scratch.dupeZ(u8, legacy_proj_dir);
                const st = pfs.statNoFollow(legacy_proj_z.ptr) catch |err| switch (err) {
                    error.NotFound => continue,
                    error.Unavailable => {
                        unreadable_folders += 1;
                        continue;
                    },
                };
                if (st.kind != .directory) continue;
                const shared_proj_dir = try projectDirForHash(scratch, sessions_root, dir_hash);
                const resolved = try resolveProjectFolderInfo(scratch, shared_proj_dir, legacy_proj_dir, dir_hash, &metawork_index);
                const in_current = if (current_hashes) |ch| isCurrentFolderHash(ch, dir_hash) else false;
                var canonical_hash: []const u8 = dir_hash;
                var is_legacy = false;
                if (resolved.folder) |folder_path| {
                    canonical_hash = try registerLegacyAliasesForFolder(scratch, &legacy_aliases, folder_path, resolved.source, in_current);
                    is_legacy = !std.mem.eql(u8, dir_hash, canonical_hash);
                } else if (current_hashes) |ch| {
                    if (in_current and !std.mem.eql(u8, dir_hash, ch.canonical[0..])) {
                        canonical_hash = try scratch.dupe(u8, ch.canonical[0..]);
                        is_legacy = true;
                    }
                }
                try legacy_dirs.append(scratch, .{
                    .dir_hash = dir_hash,
                    .proj_dir = legacy_proj_dir,
                    .folder = resolved.folder,
                    .source = resolved.source,
                    .canonical_hash = canonical_hash,
                    .is_legacy = is_legacy,
                    .in_current_folder = in_current,
                });
            }
        }
        for (legacy_dirs.items) |*item| {
            if (legacy_aliases.get(item.dir_hash)) |alias| {
                item.canonical_hash = alias.canonical_hash;
                item.is_legacy = true;
                if (alias.in_current_folder) item.in_current_folder = true;
                if (item.folder == null and alias.folder != null) {
                    item.folder = alias.folder;
                    item.source = alias.source;
                }
            }
        }
        for ([_]bool{ false, true }) |want_legacy| {
            for (legacy_dirs.items) |item| {
                if (item.is_legacy != want_legacy) continue;
                appendProjectDirSessionsWith(allocator, scratch, &list, &seen_ids, item.proj_dir, sessions_root.path, .{
                    .folder = item.folder,
                    .folder_source = item.source,
                    .in_current_folder = item.in_current_folder,
                    .folder_hash = item.canonical_hash,
                    .modified_after_ms = options.modified_after_ms,
                    .modified_before_ms = options.modified_before_ms,
                }) catch |err| switch (err) {
                    error.FolderUnreadable => unreadable_folders += 1,
                    error.OutOfMemory => return error.OutOfMemory,
                };
            }
        }
    }

    const out = try list.toOwnedSlice(allocator);
    std.sort.heap(SessionListEntry, out, {}, struct {
        fn lt(_: void, a: SessionListEntry, b: SessionListEntry) bool {
            return a.last_modified_ns > b.last_modified_ns;
        }
    }.lt);
    return .{
        .sessions = out,
        .unreadable_folders = unreadable_folders,
    };
}

fn freeSessionEntryFields(e: SessionListEntry, allocator: std.mem.Allocator) void {
    allocator.free(e.id);
    allocator.free(e.path);
    allocator.free(e.title);
    if (e.model.len > 0) allocator.free(e.model);
    if (e.writer_product.len > 0) allocator.free(e.writer_product);
    if (e.kernel_version.len > 0) allocator.free(e.kernel_version);
    if (e.creator_product.len > 0) allocator.free(e.creator_product);
    if (e.title_guess.len > 0) allocator.free(e.title_guess);
    if (e.auto_title.len > 0) allocator.free(e.auto_title);
    if (e.custom_title.len > 0) allocator.free(e.custom_title);
    if (e.folder) |f| allocator.free(f);
    if (e.folder_hash.len > 0) allocator.free(e.folder_hash);
}

fn parseFormatVersionValue(v: ?std.json.Value) error{InvalidMeta}!u32 {
    const val = v orelse return FORMAT_VERSION;
    if (val != .integer) return error.InvalidMeta;
    if (val.integer <= 0) return error.InvalidMeta;
    return std.math.cast(u32, val.integer) orelse std.math.maxInt(u32);
}

fn readMetaBytes(session_dir: []const u8, allocator: std.mem.Allocator) ![]u8 {
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/meta.json\x00", .{session_dir});
    const fd = openSessionFile(@ptrCast(path.ptr));
    if (fd < 0) return if (isNotFoundErrno()) error.NotFound else error.OpenFailed;
    defer _ = pfs.close(fd);

    var all = std.ArrayList(u8).empty;
    errdefer all.deinit(allocator);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = try readChunk(fd, &buf);
        if (n == 0) break;
        const count: usize = @intCast(n);
        if (all.items.len > MAX_META_BYTES - count) return error.MetaTooLarge;
        try all.appendSlice(allocator, buf[0..count]);
    }
    return all.toOwnedSlice(allocator);
}

pub fn parseFormatInfoFromBytes(bytes: []const u8, allocator: std.mem.Allocator) !FormatInfo {
    const repaired = if (std.unicode.utf8ValidateSlice(bytes)) null else try utf8.repairInvalidUtf8(allocator, bytes);
    defer if (repaired) |owned| allocator.free(owned);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, repaired orelse bytes, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidMeta;
    const obj = parsed.value.object;
    const fmt_ver = try parseFormatVersionValue(obj.get("format_version"));
    const wp_str = if (obj.get("writer_product")) |v| (if (v == .string) v.string else "") else "";
    const kv_str = if (obj.get("kernel_version")) |v| (if (v == .string) v.string else "") else "";
    const wp_owned = if (wp_str.len > 0) try allocator.dupe(u8, wp_str) else "";
    errdefer if (wp_owned.len > 0) allocator.free(wp_owned);
    const kv_owned = if (kv_str.len > 0) try allocator.dupe(u8, kv_str) else "";
    return .{
        .format_version = fmt_ver,
        .writer_product = wp_owned,
        .kernel_version = kv_owned,
    };
}

pub fn readFormatInfo(session_dir: []const u8, allocator: std.mem.Allocator) !FormatInfo {
    const bytes = readMetaBytes(session_dir, allocator) catch |err| switch (err) {
        error.NotFound => return FormatInfo{},
        else => return err,
    };
    defer allocator.free(bytes);
    return parseFormatInfoFromBytes(bytes, allocator);
}

const PartialFormatScan = enum { future, invalid, truncated_v1 };

fn parsePositiveFormatVersionDigits(raw: []const u8) ?u32 {
    if (raw.len == 0) return null;
    for (raw) |c| if (c < '0' or c > '9') return null;
    const parsed = std.fmt.parseInt(u64, raw, 10) catch {
        for (raw) |c| if (c != '0') return std.math.maxInt(u32);
        return null;
    };
    if (parsed == 0) return null;
    return std.math.cast(u32, parsed) orelse std.math.maxInt(u32);
}

fn isJsonDelimiter(c: u8) bool {
    return c == ',' or c == '}' or c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

fn trailingKeyCouldBeFormatVersion(tail: []const u8) bool {
    var rest = std.mem.trimStart(u8, tail, " \t\r\n");
    if (rest.len == 0) return false;
    if (rest[0] == ',') {
        rest = std.mem.trimStart(u8, rest[1..], " \t\r\n");
        if (rest.len == 0) return false;
    }
    if (rest[0] != '"') return false;
    const partial = rest[1..];
    if (partial.len == 0) return false;
    if (std.mem.indexOfScalar(u8, partial, '\\') != null) return true;
    const end = std.mem.indexOfScalar(u8, partial, '"') orelse partial.len;
    const key_prefix = partial[0..end];
    if (key_prefix.len == 0) return false;
    return std.mem.startsWith(u8, "format_version", key_prefix);
}

fn scanPartialFormatVersion(bytes: []const u8, allocator: std.mem.Allocator) error{OutOfMemory}!PartialFormatScan {
    const repaired = if (std.unicode.utf8ValidateSlice(bytes)) null else try utf8.repairInvalidUtf8(allocator, bytes);
    defer if (repaired) |owned| allocator.free(owned);
    const input = repaired orelse bytes;

    var scanner = std.json.Scanner.initCompleteInput(allocator, input);
    defer scanner.deinit();
    const first = scanner.next() catch return .invalid;
    if (first != .object_begin) return .invalid;

    var saw_future = false;
    var saw_confirmed_v1 = false;
    while (true) {
        const key_start = scanner.cursor;
        const key_tok = nextJsonToken(&scanner, allocator) catch |err| {
            if (saw_future) return .future;
            if (err == error.UnexpectedEndOfInput and saw_confirmed_v1 and !trailingKeyCouldBeFormatVersion(input[key_start..])) {
                return .truncated_v1;
            }
            return .invalid;
        };
        defer freeJsonToken(allocator, key_tok);
        if (key_tok == .object_end) {
            return if (saw_future) .future else .invalid;
        }
        const key = tokenAsString(key_tok) orelse return .invalid;
        if (std.mem.eql(u8, key, "format_version")) {
            const val_tok = nextJsonToken(&scanner, allocator) catch return if (saw_future) .future else .invalid;
            defer freeJsonToken(allocator, val_tok);
            const raw_num = switch (val_tok) {
                .number, .allocated_number => |s| s,
                else => return if (saw_future) .future else .invalid,
            };
            if (parsePositiveFormatVersionDigits(raw_num)) |ver| {
                if (ver > FORMAT_VERSION) {
                    saw_future = true;
                } else if (scanner.cursor < input.len and isJsonDelimiter(input[scanner.cursor])) {
                    saw_confirmed_v1 = true;
                } else {
                    return if (saw_future) .future else .invalid;
                }
            } else {
                return if (saw_future) .future else .invalid;
            }
        } else {
            scanner.skipValue() catch |err| {
                if (saw_future) return .future;
                return if (err == error.UnexpectedEndOfInput and saw_confirmed_v1) .truncated_v1 else .invalid;
            };
        }
    }
}

pub fn checkWritableMetaBytes(bytes: []const u8, allocator: std.mem.Allocator) error{ UnsupportedTranscriptFormat, InvalidMeta, OutOfMemory }!void {
    const info = parseFormatInfoFromBytes(bytes, allocator) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidMeta => return error.InvalidMeta,
        else => return switch (try scanPartialFormatVersion(bytes, allocator)) {
            .future => error.UnsupportedTranscriptFormat,
            .invalid, .truncated_v1 => error.InvalidMeta,
        },
    };
    defer info.deinit(allocator);
    if (info.isFutureFormat()) return error.UnsupportedTranscriptFormat;
}

pub fn checkRestorableMetaBytes(bytes: []const u8, allocator: std.mem.Allocator) error{ UnsupportedTranscriptFormat, InvalidMeta, OutOfMemory }!void {
    const info = parseFormatInfoFromBytes(bytes, allocator) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidMeta => return error.InvalidMeta,
        else => return switch (try scanPartialFormatVersion(bytes, allocator)) {
            .future => error.UnsupportedTranscriptFormat,
            .invalid => error.InvalidMeta,
            .truncated_v1 => {},
        },
    };
    defer info.deinit(allocator);
    if (info.isFutureFormat()) return error.UnsupportedTranscriptFormat;
}

pub fn checkWritableFormat(session_dir: []const u8, allocator: std.mem.Allocator) error{ UnsupportedTranscriptFormat, MetaTooLarge, InvalidMeta, OpenFailed, ReadFailed, OutOfMemory }!void {
    const bytes = readMetaBytes(session_dir, allocator) catch |err| switch (err) {
        error.NotFound => return,
        error.OutOfMemory => return error.OutOfMemory,
        error.MetaTooLarge => return error.MetaTooLarge,
        error.OpenFailed => return error.OpenFailed,
        error.ReadFailed => return error.ReadFailed,
        else => return error.ReadFailed,
    };
    defer allocator.free(bytes);
    try checkWritableMetaBytes(bytes, allocator);
}

pub fn checkRestorableFormat(session_dir: []const u8, allocator: std.mem.Allocator) error{ UnsupportedTranscriptFormat, MetaTooLarge, InvalidMeta, OpenFailed, ReadFailed, OutOfMemory }!void {
    const bytes = readMetaBytes(session_dir, allocator) catch |err| switch (err) {
        error.NotFound => return,
        error.OutOfMemory => return error.OutOfMemory,
        error.MetaTooLarge => return error.MetaTooLarge,
        error.OpenFailed => return error.OpenFailed,
        error.ReadFailed => return error.ReadFailed,
        else => return error.ReadFailed,
    };
    defer allocator.free(bytes);
    try checkRestorableMetaBytes(bytes, allocator);
}

fn isKnownMetaKey(key: []const u8) bool {
    return std.mem.eql(u8, key, "format_version") or
        std.mem.eql(u8, key, "writer_product") or
        std.mem.eql(u8, key, "creator_product") or
        std.mem.eql(u8, key, "kernel_version") or
        std.mem.eql(u8, key, "model") or
        std.mem.eql(u8, key, "created_at_ms") or
        std.mem.eql(u8, key, "last_modified_ns") or
        std.mem.eql(u8, key, "message_count") or
        std.mem.eql(u8, key, "title_guess") or
        std.mem.eql(u8, key, "auto_title") or
        std.mem.eql(u8, key, "custom_title") or
        std.mem.eql(u8, key, "custom_title_updated_at_ns") or
        std.mem.eql(u8, key, "auto_title_updated_at_ns") or
        std.mem.eql(u8, key, "archived") or
        std.mem.eql(u8, key, "archived_updated_at_ns") or
        std.mem.eql(u8, key, "compact_boundary") or
        std.mem.eql(u8, key, "compact_summary");
}

pub fn extractMetaExtrasJson(meta_bytes: []const u8, allocator: std.mem.Allocator) ![]u8 {
    const repaired = if (std.unicode.utf8ValidateSlice(meta_bytes)) null else try utf8.repairInvalidUtf8(allocator, meta_bytes);
    defer if (repaired) |owned| allocator.free(owned);
    const input = repaired orelse meta_bytes;

    var scanner = std.json.Scanner.initCompleteInput(allocator, input);
    defer scanner.deinit();
    if ((try scanner.peekNextTokenType()) != .object_begin) return error.InvalidMeta;
    _ = try scanner.next();

    var extras = std.ArrayList(u8).empty;
    errdefer extras.deinit(allocator);

    while (true) {
        const next_type = try scanner.peekNextTokenType();
        if (next_type == .object_end) {
            _ = try scanner.next();
            break;
        }
        if (next_type != .string) return error.InvalidMeta;
        const kv = try scanObjectKeyRawAndDecoded(&scanner, allocator);
        defer freeJsonToken(allocator, kv.tok);
        const key = tokenAsString(kv.tok) orelse return error.InvalidMeta;
        if (isKnownMetaKey(key)) {
            try scanner.skipValue();
        } else {
            const val_raw = try scanRawValue(&scanner);
            try appendExtraEntry(&extras, allocator, kv.key_raw, val_raw);
        }
    }
    if ((try scanner.next()) != .end_of_document) return error.InvalidMeta;
    return extras.toOwnedSlice(allocator);
}

pub fn hasTranscriptFile(session_dir: []const u8) bool {
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = std.fmt.bufPrintZ(&path_buf, "{s}/transcript.jsonl", .{session_dir}) catch return false;
    return pfs.exists(path.ptr);
}

pub fn isDeleted(session_dir: []const u8) bool {
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = std.fmt.bufPrintZ(&path_buf, "{s}/transcript.jsonl", .{session_dir}) catch return false;
    if (pfs.presence(path.ptr) != .absent) return false;
    const project_dir = std.fmt.bufPrintZ(&path_buf, "{s}", .{std.fs.path.dirname(session_dir) orelse return false}) catch return false;
    if (pfs.presence(project_dir.ptr) == .absent) return true;
    const project = pfs.statNoFollow(project_dir.ptr) catch return false;
    return project.kind != .regular;
}

test "a saved session is deleted when its transcript is gone, not when its project directory cannot hold one" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    try tmp.dir.createDirPath(std.testing.io, "project/kept");
    try tmp.dir.createDirPath(std.testing.io, "project/empty");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "project/kept/transcript.jsonl", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "blocked", .data = "" });
    for ([_]struct { []const u8, bool }{
        .{ "project/kept", false },
        .{ "project/empty", true },
        .{ "project/gone", true },
        .{ "nowhere/gone", true },
        .{ "blocked/session", false },
    }) |case| {
        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        try std.testing.expectEqual(case[1], isDeleted(try std.fmt.bufPrint(&dir_buf, "{s}/{s}", .{ root, case[0] })));
    }
}

pub fn transcriptFileByteSize(session_dir: []const u8) u64 {
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = std.fmt.bufPrintZ(&path_buf, "{s}/transcript.jsonl", .{session_dir}) catch return 0;
    const st = pfs.statNoFollow(path.ptr) catch return 0;
    return if (st.kind == .regular) st.size else 0;
}

pub fn readSessionMeta(session_dir: []const u8, allocator: std.mem.Allocator) !SessionMeta {
    var result = try readMetaJsonWithSize(session_dir, allocator, false);
    defer result.parsed.deinit();
    const root = result.parsed.value;
    const obj = root.object;
    const fmt_ver = try parseFormatVersionValue(obj.get("format_version"));
    const title_v = obj.get("title_guess") orelse std.json.Value{ .string = "" };
    const model_v = obj.get("model") orelse std.json.Value{ .string = "" };
    const lm_v = obj.get("last_modified_ns") orelse std.json.Value{ .integer = 0 };
    const mc_v = obj.get("message_count") orelse std.json.Value{ .integer = 0 };
    const wp_str = if (obj.get("writer_product")) |v| (if (v == .string) v.string else "") else "";
    const cp_raw = if (obj.get("creator_product")) |v| (if (v == .string and v.string.len > 0) v.string else "") else "";
    const cp_str = if (cp_raw.len > 0) cp_raw else wp_str;
    const kv_str = if (obj.get("kernel_version")) |v| (if (v == .string) v.string else "") else "";
    const auto_str = if (obj.get("auto_title")) |v| (if (v == .string) v.string else "") else "";
    const custom_str = if (obj.get("custom_title")) |v| (if (v == .string) v.string else "") else "";
    const archived = if (obj.get("archived")) |v| (if (v == .bool) v.bool else false) else false;
    const cb_v = obj.get("compact_boundary");
    const compact_boundary: usize = if (cb_v) |v| (if (v == .integer) std.math.cast(usize, v.integer) orelse 0 else 0) else 0;
    const cs_v = obj.get("compact_summary");
    const cs_str: ?[]const u8 = if (cs_v) |v| (if (v == .string) v.string else null) else null;

    const message_count = if (mc_v == .integer) std.math.cast(usize, mc_v.integer) orelse return error.InvalidMeta else 0;
    const last_modified_ns: i128 = if (lm_v == .integer) lm_v.integer else 0;
    const explicit_created_ms: i64 = blk: {
        const v = obj.get("created_at_ms") orelse break :blk 0;
        if (v != .integer or v.integer <= 0) break :blk 0;
        break :blk std.math.cast(i64, v.integer) orelse 0;
    };
    const created_at_ms = resolveCreatedAtMs(explicit_created_ms, session_dir, true, last_modified_ns);

    const stored_title = if (title_v == .string) title_v.string else "";
    const rederived = if (context_blocks.isRenderedPrefix(stored_title) or std.mem.startsWith(u8, stored_title, SKILL_INVOCATION_LEAD))
        try cachedRederivedTitle(session_dir, stored_title, allocator)
    else
        null;
    const title_guess = if (rederived) |r| r else if (stored_title.len > 0) try allocator.dupe(u8, stored_title) else "";
    errdefer if (title_guess.len > 0) allocator.free(title_guess);
    const model_src = if (model_v == .string) model_v.string else "";
    const model = if (model_src.len > 0) try allocator.dupe(u8, model_src) else "";
    errdefer if (model.len > 0) allocator.free(model);
    const writer_product = if (wp_str.len > 0) try allocator.dupe(u8, wp_str) else "";
    errdefer if (writer_product.len > 0) allocator.free(writer_product);
    const creator_product = if (cp_str.len > 0) try allocator.dupe(u8, cp_str) else "";
    errdefer if (creator_product.len > 0) allocator.free(creator_product);
    const kernel_version = if (kv_str.len > 0) try allocator.dupe(u8, kv_str) else "";
    errdefer if (kernel_version.len > 0) allocator.free(kernel_version);
    const auto_title = if (auto_str.len > 0) try allocator.dupe(u8, auto_str) else "";
    errdefer if (auto_title.len > 0) allocator.free(auto_title);
    const custom_title = if (custom_str.len > 0) try allocator.dupe(u8, custom_str) else "";
    errdefer if (custom_title.len > 0) allocator.free(custom_title);
    const compact_summary: ?[]const u8 = if (cs_str) |s| try allocator.dupe(u8, s) else null;

    return .{
        .format_version = fmt_ver,
        .writer_product = writer_product,
        .creator_product = creator_product,
        .kernel_version = kernel_version,
        .model = model,
        .created_at_ms = created_at_ms,
        .last_modified_ns = last_modified_ns,
        .message_count = message_count,
        .title_guess = title_guess,
        .auto_title = auto_title,
        .custom_title = custom_title,
        .archived = archived,
        .byte_size = result.meta_byte_size + transcriptFileByteSize(session_dir),
        .compact_boundary = compact_boundary,
        .compact_summary = compact_summary,
    };
}

fn rederivedTitle(session_dir: []const u8, allocator: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/transcript.jsonl\x00", .{session_dir}) catch return null;
    const fd = openSessionFile(@ptrCast(path.ptr));
    if (fd < 0) return null;
    defer _ = pfs.close(fd);

    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(allocator);
    var chunk: [4096]u8 = undefined;
    var line_start: usize = 0;
    var saw_image = false;
    while (true) {
        while (std.mem.indexOfScalarPos(u8, bytes.items, line_start, '\n')) |nl| {
            const line = bytes.items[line_start..nl];
            line_start = nl + 1;
            if (line.len == 0) continue;
            const m = (try parseTitleLine(line, allocator)) orelse return null;
            defer m.deinit(allocator);
            if (messageTitle(m)) |source| {
                var title_buf: TitleBuffer = undefined;
                return try allocator.dupe(u8, displayTitle(source, &title_buf));
            }
            if (hasUserImage(m)) saw_image = true;
        }
        const room = LEGACY_TITLE_SCAN_BYTES - bytes.items.len;
        if (room == 0) return null;
        const n = readChunk(fd, chunk[0..@min(chunk.len, room)]) catch return null;
        if (n == 0) return if (saw_image) try allocator.dupe(u8, IMAGE_TITLE) else null;
        try bytes.appendSlice(allocator, chunk[0..n]);
    }
}

fn parseTitleLine(line: []const u8, allocator: std.mem.Allocator) error{OutOfMemory}!?msg_mod.Message {
    if (parseMessageLine(line, allocator)) |m| return m else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    const repaired = try utf8.repairInvalidUtf8(allocator, line);
    defer allocator.free(repaired);
    const m = parseMessageLine(repaired, allocator) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else null;
    return m;
}

const MetaJsonWithSize = struct {
    parsed: std.json.Parsed(std.json.Value),
    meta_byte_size: u64,
    needs_repair: bool,
};

fn readMetaJsonWithSize(session_dir: []const u8, allocator: std.mem.Allocator, persist_repairs: bool) !MetaJsonWithSize {
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/meta.json\x00", .{session_dir});
    const fd = openSessionFile(@ptrCast(path.ptr));
    if (fd < 0) return if (isNotFoundErrno()) error.NotFound else error.OpenFailed;
    var source_open = true;
    defer {
        if (source_open) _ = pfs.close(fd);
    }

    var all = std.ArrayList(u8).empty;
    defer all.deinit(allocator);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = try readChunk(fd, &buf);
        if (n == 0) break;
        const count: usize = @intCast(n);
        if (all.items.len > MAX_META_BYTES - count) return error.MetaTooLarge;
        try all.appendSlice(allocator, buf[0..count]);
    }

    const repaired = if (std.unicode.utf8ValidateSlice(all.items)) null else try utf8.repairInvalidUtf8(allocator, all.items);
    defer if (repaired) |bytes| allocator.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, repaired orelse all.items, .{ .allocate = .alloc_always });
    errdefer parsed.deinit();
    if (parsed.value != .object) return error.InvalidMeta;
    const repairable = repaired != null and repaired.?.len <= MAX_META_BYTES;
    if (persist_repairs) {
        const fmt_ver = parseFormatVersionValue(parsed.value.object.get("format_version")) catch return error.InvalidMeta;
        if (fmt_ver <= FORMAT_VERSION) {
            if (repaired) |bytes| if (repairable) {
                _ = pfs.close(fd);
                source_open = false;
                replaceMetaFile(session_dir, all.items, bytes) catch |err| {
                    log.warn("transcript", "could not persist repaired meta.json in {s}: {s}", .{ session_dir, @errorName(err) });
                };
            };
        }
    }
    return .{ .parsed = parsed, .meta_byte_size = all.items.len, .needs_repair = repairable and !persist_repairs };
}

const MetaPatch = union(enum) {
    rename: []const u8,
    set_archived: bool,
    set_auto_title_if_not_custom: []const u8,
};

const LEGACY_TITLE_CACHE_LEN: usize = 64;
const LEGACY_TITLE_CACHE_MAX_DIR: usize = 512;

const LegacyTitleCacheEntry = struct {
    valid: bool = false,
    dir_len: u16 = 0,
    dir_buf: [LEGACY_TITLE_CACHE_MAX_DIR]u8 = undefined,
    stored_hash: u64 = 0,
    size: u64 = 0,
    modified_ns: i128 = 0,
    changed_ns: i128 = 0,
    device: u64 = 0,
    inode: u64 = 0,
    title_len: u16 = 0,
    title_buf: [MAX_CUSTOM_TITLE_BYTES]u8 = undefined,
};

var legacy_title_cache_mutex: sync.Mutex = .{};
var legacy_title_cache: [LEGACY_TITLE_CACHE_LEN]LegacyTitleCacheEntry = [_]LegacyTitleCacheEntry{.{}} ** LEGACY_TITLE_CACHE_LEN;
var legacy_title_cache_next: usize = 0;

fn cachedRederivedTitle(session_dir: []const u8, stored_title: []const u8, allocator: std.mem.Allocator) !?[]u8 {
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = std.fmt.bufPrintZ(&path_buf, "{s}/transcript.jsonl", .{session_dir}) catch return try rederivedTitle(session_dir, allocator);
    const st = pfs.statNoFollowByHandle(path.ptr) catch return try rederivedTitle(session_dir, allocator);
    if (st.kind != .regular) return null;
    const stored_hash = std.hash.Wyhash.hash(0, stored_title);
    if (try lookupLegacyTitleCache(allocator, session_dir, stored_hash, st)) |hit| return hit;
    const derived = try rederivedTitle(session_dir, allocator);
    if (derived) |title| storeLegacyTitleCache(session_dir, stored_hash, st, title);
    return derived;
}

fn lookupLegacyTitleCache(
    allocator: std.mem.Allocator,
    session_dir: []const u8,
    stored_hash: u64,
    st: pfs.PathStat,
) error{OutOfMemory}!?[]u8 {
    if (session_dir.len > LEGACY_TITLE_CACHE_MAX_DIR) return null;
    legacy_title_cache_mutex.lock();
    defer legacy_title_cache_mutex.unlock();
    for (&legacy_title_cache) |*entry| {
        if (!entry.valid) continue;
        if (entry.stored_hash != stored_hash or entry.size != st.size or entry.modified_ns != st.modified_ns or entry.changed_ns != st.changed_ns or entry.device != st.device or entry.inode != st.inode) continue;
        if (entry.dir_len != session_dir.len) continue;
        if (!std.mem.eql(u8, entry.dir_buf[0..entry.dir_len], session_dir)) continue;
        return try allocator.dupe(u8, entry.title_buf[0..entry.title_len]);
    }
    return null;
}

fn storeLegacyTitleCache(
    session_dir: []const u8,
    stored_hash: u64,
    st: pfs.PathStat,
    title: []const u8,
) void {
    if (session_dir.len > LEGACY_TITLE_CACHE_MAX_DIR or title.len > MAX_CUSTOM_TITLE_BYTES) return;
    legacy_title_cache_mutex.lock();
    defer legacy_title_cache_mutex.unlock();
    const idx = blk: {
        for (&legacy_title_cache, 0..) |*entry, i| {
            if (entry.valid and entry.dir_len == session_dir.len and std.mem.eql(u8, entry.dir_buf[0..entry.dir_len], session_dir)) break :blk i;
        }
        const slot = legacy_title_cache_next;
        legacy_title_cache_next = (legacy_title_cache_next + 1) % LEGACY_TITLE_CACHE_LEN;
        break :blk slot;
    };
    var entry: LegacyTitleCacheEntry = .{
        .valid = true,
        .dir_len = @intCast(session_dir.len),
        .stored_hash = stored_hash,
        .size = st.size,
        .modified_ns = st.modified_ns,
        .changed_ns = st.changed_ns,
        .device = st.device,
        .inode = st.inode,
        .title_len = @intCast(title.len),
    };
    @memcpy(entry.dir_buf[0..session_dir.len], session_dir);
    @memcpy(entry.title_buf[0..title.len], title);
    legacy_title_cache[idx] = entry;
}

fn mapFileLockError(err: file_lock.LockError) MetaMutationError {
    return switch (err) {
        error.NoParentDir => error.NotFound,
        error.AccessDenied => error.AccessDenied,
        error.LockBusy => error.LockBusy,
        error.PathTooLong => error.PathTooLong,
        error.NoSpace => error.NoSpace,
    };
}

fn mapSessionLockError(err: session_lock.AcquireError) MetaMutationError {
    return switch (err) {
        error.SessionAlreadyOpen => error.SessionOpen,
        error.HandoffInProgress => error.HandoffInProgress,
        error.NoParentDir => error.NotFound,
        error.AccessDenied => error.AccessDenied,
        error.PathTooLong => error.PathTooLong,
        error.SessionLockFailed => error.LockBusy,
    };
}

fn applyMetaPatchUnderLocks(
    allocator: std.mem.Allocator,
    session_dir: []const u8,
    patch: MetaPatch,
    fallback_model: ?[]const u8,
    fallback_product: ?[]const u8,
) MetaMutationError!bool {
    const existing_meta = readMetaBytes(session_dir, allocator) catch |err| switch (err) {
        error.NotFound => null,
        error.OutOfMemory => return error.OutOfMemory,
        error.MetaTooLarge => return error.MetaTooLarge,
        error.OpenFailed => return error.OpenFailed,
        error.ReadFailed => return error.ReadFailed,
        error.NoSpaceLeft => return error.PathTooLong,
    };
    defer if (existing_meta) |bytes| allocator.free(bytes);

    if (existing_meta == null and fallback_model == null) return error.NotFound;

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var writer_product: []const u8 = fallback_product orelse DEFAULT_WRITER_PRODUCT;
    var kernel_ver: []const u8 = KERNEL_VERSION;
    var fields: MetaFields = .{
        .model = fallback_model orelse "",
        .message_count = 0,
        .title_guess = "",
        .compact_boundary = 0,
        .compact_summary = null,
    };
    var last_modified_ns: i128 = util_time.nowWallNs();
    var persistence: MetaPersistence = .{
        .creator_product = fallback_product orelse DEFAULT_WRITER_PRODUCT,
        .created_at_ms = resolveCreatedAtMs(0, session_dir, false, last_modified_ns),
    };
    var preserved_extras: ?[]const u8 = null;

    if (existing_meta) |bytes| {
        try checkWritableMetaBytes(bytes, allocator);
        const repaired = if (std.unicode.utf8ValidateSlice(bytes)) null else try utf8.repairInvalidUtf8(arena, bytes);
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, repaired orelse bytes, .{}) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidMeta,
        };
        if (parsed != .object) return error.InvalidMeta;
        const obj = parsed.object;
        if (obj.get("writer_product")) |v| if (v == .string and v.string.len > 0) {
            writer_product = v.string;
        };
        if (obj.get("kernel_version")) |v| if (v == .string and v.string.len > 0) {
            kernel_ver = v.string;
        };
        if (obj.get("model")) |v| if (v == .string) {
            fields.model = v.string;
        };
        if (obj.get("message_count")) |v| if (v == .integer) {
            fields.message_count = std.math.cast(usize, v.integer) orelse return error.InvalidMeta;
        };
        if (obj.get("title_guess")) |v| if (v == .string) {
            fields.title_guess = v.string;
        };
        if (obj.get("compact_boundary")) |v| if (v == .integer) {
            fields.compact_boundary = std.math.cast(usize, v.integer) orelse return error.InvalidMeta;
        };
        if (obj.get("compact_summary")) |v| if (v == .string) {
            fields.compact_summary = v.string;
        };
        if (obj.get("last_modified_ns")) |v| if (v == .integer) {
            last_modified_ns = v.integer;
        };
        const raw_creator = if (obj.get("creator_product")) |v| (if (v == .string and v.string.len > 0) v.string else "") else "";
        const raw_writer = if (obj.get("writer_product")) |v| (if (v == .string and v.string.len > 0) v.string else "") else "";
        persistence.creator_product = if (raw_creator.len > 0) raw_creator else if (raw_writer.len > 0) raw_writer else writer_product;
        const explicit_created: i64 = blk: {
            const v = obj.get("created_at_ms") orelse break :blk 0;
            if (v != .integer or v.integer <= 0) break :blk 0;
            break :blk std.math.cast(i64, v.integer) orelse 0;
        };
        persistence.created_at_ms = resolveCreatedAtMs(explicit_created, session_dir, true, last_modified_ns);
        persistence.auto_title = if (obj.get("auto_title")) |v| (if (v == .string) v.string else "") else "";
        persistence.custom_title = if (obj.get("custom_title")) |v| (if (v == .string) v.string else "") else "";
        persistence.archived = if (obj.get("archived")) |v| (if (v == .bool) v.bool else false) else false;
        persistence.custom_title_updated_at_ns = parsePositiveNsField(obj, "custom_title_updated_at_ns");
        persistence.auto_title_updated_at_ns = parsePositiveNsField(obj, "auto_title_updated_at_ns");
        persistence.archived_updated_at_ns = parsePositiveNsField(obj, "archived_updated_at_ns");
        preserved_extras = extractMetaExtrasJson(bytes, arena) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidMeta,
        };
    }

    const patch_ns = util_time.nowWallNs();
    switch (patch) {
        .rename => |new_title| {
            persistence.custom_title = new_title;
            persistence.custom_title_updated_at_ns = @max(patch_ns, persistence.custom_title_updated_at_ns + 1);
        },
        .set_archived => |flag| {
            persistence.archived = flag;
            persistence.archived_updated_at_ns = @max(patch_ns, persistence.archived_updated_at_ns + 1);
        },
        .set_auto_title_if_not_custom => |new_auto| {
            if (persistence.custom_title.len > 0) return false;
            persistence.auto_title = new_auto;
            persistence.auto_title_updated_at_ns = @max(patch_ns, persistence.auto_title_updated_at_ns + 1);
        },
    }

    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    renderMeta(&aw.writer, fields, last_modified_ns, writer_product, kernel_ver, persistence, preserved_extras) catch return error.OutOfMemory;
    if (aw.written().len > MAX_META_BYTES) return error.MetaTooLarge;
    writePreparedMetaFile(session_dir, aw.written()) catch |err| return switch (err) {
        error.NoSpaceLeft => error.PathTooLong,
        error.MetaTooLarge => error.MetaTooLarge,
        error.AccessDenied => error.AccessDenied,
        error.NoSpace => error.NoSpace,
        error.NoParentDir => error.NoParentDir,
        error.PathTooLong => error.PathTooLong,
        error.OpenFailed => error.OpenFailed,
        error.WriteFailed => error.WriteFailed,
        error.SyncFailed => error.SyncFailed,
        error.RenameFailed => error.RenameFailed,
        else => error.WriteFailed,
    };
    return true;
}

const META_LOCK_RETRY_BUDGET_MS: u64 = 250;
const META_LOCK_RETRY_STEP_MS: u64 = 10;

fn mutateInactiveSessionDir(allocator: std.mem.Allocator, session_dir: []const u8, patch: MetaPatch) MetaMutationError!void {
    const dir_z = try allocator.dupeZ(u8, session_dir);
    defer allocator.free(dir_z);
    const st = pfs.statNoFollow(dir_z.ptr) catch |err| return switch (err) {
        error.NotFound => error.NotFound,
        error.Unavailable => if (isAccessErrno()) error.AccessDenied else error.OpenFailed,
    };
    if (st.kind != .directory) return error.NotDirectory;

    var meta_path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const meta_path = std.fmt.bufPrintZ(&meta_path_buf, "{s}/meta.json", .{session_dir}) catch return error.PathTooLong;
    const meta_st = pfs.statNoFollow(meta_path.ptr) catch |err| return switch (err) {
        error.NotFound => error.NotFound,
        error.Unavailable => if (isAccessErrno()) error.AccessDenied else error.OpenFailed,
    };
    if (meta_st.kind != .regular) return error.InvalidMeta;

    try checkWritableFormat(session_dir, allocator);

    var lock_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const lock_path = std.fmt.bufPrint(&lock_buf, "{s}/transcript.jsonl", .{session_dir}) catch return error.PathTooLong;
    const deadline = util_time.nowMs() + META_LOCK_RETRY_BUDGET_MS;
    var held: session_lock.SessionLock = .{};
    var lock: file_lock.Lock = undefined;
    while (true) {
        held = session_lock.SessionLock.acquire(session_dir) catch |err| {
            const mapped = mapSessionLockError(err);
            if ((mapped == error.SessionOpen or mapped == error.LockBusy) and util_time.nowMs() < deadline) {
                util_time.sleepMs(META_LOCK_RETRY_STEP_MS);
                continue;
            }
            return mapped;
        };
        lock = file_lock.acquire(lock_path, .{}) catch |err| {
            held.release();
            const mapped = mapFileLockError(err);
            if ((mapped == error.SessionOpen or mapped == error.LockBusy) and util_time.nowMs() < deadline) {
                util_time.sleepMs(META_LOCK_RETRY_STEP_MS);
                continue;
            }
            return mapped;
        };
        break;
    }
    defer held.release();
    defer lock.release();

    _ = try applyMetaPatchUnderLocks(allocator, session_dir, patch, null, null);
}

pub fn renameSessionDir(allocator: std.mem.Allocator, session_dir: []const u8, custom_title: []const u8) MetaMutationError!void {
    try validateCustomTitle(custom_title);
    try mutateInactiveSessionDir(allocator, session_dir, .{ .rename = custom_title });
}

pub fn renameSession(
    allocator: std.mem.Allocator,
    state_root: StateRoot,
    cwd: []const u8,
    id: SessionId,
    custom_title: []const u8,
) MetaMutationError!void {
    try validateCustomTitle(custom_title);
    const dir = (try resolveExistingSessionDir(allocator, state_root, cwd, id)) orelse
        try sessionDir(allocator, state_root, cwd, id);
    defer allocator.free(dir);
    try mutateInactiveSessionDir(allocator, dir, .{ .rename = custom_title });
}

pub fn setArchivedDir(allocator: std.mem.Allocator, session_dir: []const u8, archived: bool) MetaMutationError!void {
    try mutateInactiveSessionDir(allocator, session_dir, .{ .set_archived = archived });
}

pub fn setArchived(
    allocator: std.mem.Allocator,
    state_root: StateRoot,
    cwd: []const u8,
    id: SessionId,
    archived: bool,
) MetaMutationError!void {
    const dir = (try resolveExistingSessionDir(allocator, state_root, cwd, id)) orelse
        try sessionDir(allocator, state_root, cwd, id);
    defer allocator.free(dir);
    try mutateInactiveSessionDir(allocator, dir, .{ .set_archived = archived });
}

pub fn freeSessionList(list: []SessionListEntry, allocator: std.mem.Allocator) void {
    for (list) |e| freeSessionEntryFields(e, allocator);
    allocator.free(list);
}

const tombstone_infix = ".deleting-";

fn isTombstoneName(name: []const u8) bool {
    if (name.len == 0 or name[0] != '.') return false;
    const infix = std.mem.indexOf(u8, name, tombstone_infix) orelse return false;
    return SessionId.fromSlice(name[1..infix]) != null and SessionId.fromSlice(name[infix + tombstone_infix.len ..]) != null;
}

const MetaStep = enum { create, write, rename };
const MarkerRoom = enum { record, empty_file, nothing };

const testing_hooks = struct {
    var before_rename: ?*const fn (session_dir: []const u8, tombstone: [:0]const u8) void = null;
    var rename_refusals: ?usize = null;
    var on_rename_refusal: ?*const fn (session_dir: []const u8) void = null;
    var write: ?*const fn (fd: pfs.Fd, bytes: []const u8) error{ NoSpace, WriteFailed }!void = null;
    var meta_stops_at: ?MetaStep = null;
    var marker_room: MarkerRoom = .record;
    var before_replace: ?*const fn (fd: pfs.Fd) error{AccessDenied}!void = null;
    var set_size: ?*const fn (fd: pfs.Fd, size: u64) error{ResizeFailed}!void = null;
    var while_writing_meta: if (@import("builtin").is_test) ?*const fn () void else void = if (@import("builtin").is_test) null else {};
};

pub const MergeMetaError = error{ OutOfMemory, InvalidLegacyMeta, InvalidSharedMeta, MetaTooLarge };

const transcript_bound_meta_keys = [_][]const u8{
    "format_version",
    "writer_product",
    "kernel_version",
    "model",
    "last_modified_ns",
    "message_count",
    "title_guess",
    "compact_boundary",
    "compact_summary",
};

const user_meta_keys = [_][]const u8{ "custom_title", "archived", "auto_title" };

fn keyIn(comptime keys: []const []const u8, key: []const u8) bool {
    inline for (keys) |k| if (std.mem.eql(u8, k, key)) return true;
    return false;
}

fn jsonScalarEql(a: std.json.Value, b: std.json.Value) bool {
    return switch (a) {
        .null => b == .null,
        .bool => |x| b == .bool and b.bool == x,
        .integer => |x| b == .integer and b.integer == x,
        .string => |x| b == .string and std.mem.eql(u8, b.string, x),
        else => false,
    };
}

fn isDefaultUserMetaValue(value: std.json.Value) bool {
    return switch (value) {
        .null => true,
        .bool => |b| !b,
        .string => |text| text.len == 0,
        else => false,
    };
}

fn userMetaTimestampKey(key: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, key, "custom_title")) return "custom_title_updated_at_ns";
    if (std.mem.eql(u8, key, "archived")) return "archived_updated_at_ns";
    if (std.mem.eql(u8, key, "auto_title")) return "auto_title_updated_at_ns";
    return null;
}

fn isUserMetaTimestampKey(key: []const u8) bool {
    return std.mem.eql(u8, key, "custom_title_updated_at_ns") or
        std.mem.eql(u8, key, "archived_updated_at_ns") or
        std.mem.eql(u8, key, "auto_title_updated_at_ns");
}

fn positiveTimestampNs(obj: std.json.ObjectMap, key: []const u8) ?i128 {
    const v = obj.get(key) orelse return null;
    if (v != .integer or v.integer <= 0) return null;
    return v.integer;
}

fn putOptionalTimestamp(merged: *std.json.ObjectMap, arena: std.mem.Allocator, ts_key: []const u8, ts: ?i128) error{OutOfMemory}!void {
    if (ts) |val| {
        if (val > 0) {
            try merged.put(arena, ts_key, .{ .integer = std.math.cast(i64, val) orelse return });
            return;
        }
    }
    _ = merged.swapRemove(ts_key);
}

pub fn mergeRefreshedMeta(
    allocator: std.mem.Allocator,
    legacy_bytes: []const u8,
    shared_bytes: []const u8,
    legacy_written_later: bool,
) MergeMetaError![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const legacy = json_depth.parseFromSliceLeaky(std.json.Value, arena, legacy_bytes, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidLegacyMeta,
    };
    if (legacy != .object) return error.InvalidLegacyMeta;
    const shared = json_depth.parseFromSliceLeaky(std.json.Value, arena, shared_bytes, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidSharedMeta,
    };
    if (shared != .object) return error.InvalidSharedMeta;

    var merged: std.json.ObjectMap = .empty;
    var legacy_it = legacy.object.iterator();
    while (legacy_it.next()) |entry| try merged.put(arena, entry.key_ptr.*, entry.value_ptr.*);
    var shared_it = shared.object.iterator();
    while (shared_it.next()) |entry| {
        const key = entry.key_ptr.*;
        const shared_value = entry.value_ptr.*;
        if (keyIn(&transcript_bound_meta_keys, key)) {
            if (!merged.contains(key)) try merged.put(arena, key, shared_value);
            continue;
        }
        if (isUserMetaTimestampKey(key)) continue;
        if (keyIn(&user_meta_keys, key)) {
            const ts_key = userMetaTimestampKey(key).?;
            const legacy_ts = positiveTimestampNs(legacy.object, ts_key);
            const shared_ts = positiveTimestampNs(shared.object, ts_key);
            const legacy_value = merged.get(key) orelse {
                try merged.put(arena, key, shared_value);
                if (shared_ts != null) try putOptionalTimestamp(&merged, arena, ts_key, shared_ts);
                continue;
            };
            if (legacy_ts != null or shared_ts != null) {
                const l_ts = legacy_ts orelse 0;
                const s_ts = shared_ts orelse 0;
                if (jsonScalarEql(legacy_value, shared_value)) {
                    try putOptionalTimestamp(&merged, arena, ts_key, @max(l_ts, s_ts));
                    continue;
                }
                if (l_ts > s_ts) {
                    try putOptionalTimestamp(&merged, arena, ts_key, legacy_ts);
                    continue;
                }
                if (s_ts > l_ts) {
                    try merged.put(arena, key, shared_value);
                    try putOptionalTimestamp(&merged, arena, ts_key, shared_ts);
                    continue;
                }
            }
            if (jsonScalarEql(legacy_value, shared_value)) continue;
            if (legacy_written_later and !(isDefaultUserMetaValue(legacy_value) and !isDefaultUserMetaValue(shared_value))) continue;
            try merged.put(arena, key, shared_value);
            continue;
        }
        try merged.put(arena, key, shared_value);
    }

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    json_depth.write(std.json.Value{ .object = merged }, .{}, &out.writer) catch |err| return switch (err) {
        error.WriteFailed => error.OutOfMemory,
        error.JsonNestingTooDeep => error.InvalidSharedMeta,
    };
    out.writer.writeAll("\n") catch return error.OutOfMemory;
    if (out.written().len > MAX_META_BYTES) return error.MetaTooLarge;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

pub const DELETED_MARKERS_DIR = ".deleted-sessions";

const DELETION_MARKER_SCHEMA = "metacodes.deleted_session.v1";
const MAX_DELETION_MARKER_BYTES: usize = 512;

const DeletionRecord = struct {
    schema_version: []const u8 = DELETION_MARKER_SCHEMA,
    session_id: []const u8,
    deleted_at_ms: i64,
};

pub fn isSessionDeleted(sessions_root: []const u8, sid: []const u8) bool {
    return recordedDeletion(sessions_root, sid) != .none;
}

pub fn isDeletionCompleteForHashes(allocator: std.mem.Allocator, sessions_root: StateRoot, hashes: CwdHashes, id: SessionId) error{OutOfMemory}!bool {
    if (recordedDeletion(sessions_root.path, id.asSlice()) != .named) return false;
    var remaining: std.ArrayList([]u8) = .empty;
    defer {
        for (remaining.items) |dir| allocator.free(dir);
        remaining.deinit(allocator);
    }
    try existingSessionDirs(allocator, sessions_root, &hashes, id, &remaining, true);
    return remaining.items.len == 0;
}

pub fn isDeletionComplete(allocator: std.mem.Allocator, sessions_root: StateRoot, cwd: []const u8, id: SessionId) error{OutOfMemory}!bool {
    if (recordedDeletion(sessions_root.path, id.asSlice()) != .named) return false;
    const hashes = try sessionCwdHashes(allocator, cwd);
    return isDeletionCompleteForHashes(allocator, sessions_root, hashes, id);
}

pub const ForgottenDeletion = struct {
    sessions_root: []const u8,
    id: SessionId,
    was_marked: bool = false,

    pub fn forget(self: *ForgottenDeletion) error{StillMarkedDeleted}!void {
        if (!isSessionDeleted(self.sessions_root, self.id.asSlice())) return;
        var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const marker_z = std.fmt.bufPrintZ(&path_buf, "{s}/" ++ DELETED_MARKERS_DIR ++ "/{s}", .{ self.sessions_root, self.id.asSlice() }) catch return error.StillMarkedDeleted;
        pfs.unlinkPath(marker_z.ptr) catch |err| if (err != error.NotFound) return error.StillMarkedDeleted;
        self.was_marked = true;
    }

    pub fn remember(self: *const ForgottenDeletion, allocator: std.mem.Allocator) void {
        if (!self.was_marked) return;
        var marker: DeletionMarker = .init(allocator, self.sessions_root, self.id);
        marker.write() catch |err|
            log.warn("transcript", "session {s} was not started over, and its deletion marker could not be put back: {s}", .{ self.id.asSlice(), @errorName(err) });
    }
};

fn deletionFromDir(dir: []const u8) ?ForgottenDeletion {
    const id_slice = std.fs.path.basename(dir);
    const id = SessionId.fromSlice(id_slice) orelse return null;
    const project_dir = std.fs.path.dirname(dir) orelse return null;
    const projects_dir = std.fs.path.dirname(project_dir) orelse return null;
    if (!std.mem.eql(u8, std.fs.path.basename(projects_dir), "projects")) return null;
    const sessions_root = std.fs.path.dirname(projects_dir) orelse return null;
    return .{ .sessions_root = sessions_root, .id = id };
}

fn recordedDeletion(sessions_root: []const u8, sid: []const u8) enum { none, named, unreadable } {
    if (sessions_root.len == 0 or SessionId.fromSlice(sid) == null) return .none;
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const marker_z = std.fmt.bufPrintZ(&path_buf, "{s}/" ++ DELETED_MARKERS_DIR ++ "/{s}", .{ sessions_root, sid }) catch return .none;
    const found = pfs.statNoFollow(marker_z.ptr) catch |err| return if (err == error.Unavailable) .unreadable else .none;
    if (found.kind != .regular) return .none;
    const fd = openSessionFile(marker_z.ptr);
    if (fd < 0) return if (isNotFoundErrno()) .none else .unreadable;
    defer _ = pfs.close(fd);
    var bytes: [MAX_DELETION_MARKER_BYTES]u8 = undefined;
    var len: usize = 0;
    while (len < bytes.len) {
        const n = readChunk(fd, bytes[len..]) catch return .unreadable;
        if (n == 0) break;
        len += n;
    }
    return if (namesDeletion(bytes[0..len], sid)) .named else .none;
}

fn namesDeletion(bytes: []const u8, sid: []const u8) bool {
    if (bytes.len == 0) return true;
    if (bytes.len == MAX_DELETION_MARKER_BYTES) return false;
    var memory: [4 * MAX_DELETION_MARKER_BYTES]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&memory);
    const record = std.json.parseFromSliceLeaky(DeletionRecord, fixed.allocator(), bytes, .{ .ignore_unknown_fields = true }) catch return false;
    return std.mem.eql(u8, record.schema_version, DELETION_MARKER_SCHEMA) and std.mem.eql(u8, record.session_id, sid);
}

const DeletionMarker = struct {
    allocator: std.mem.Allocator,
    sessions_root: []const u8,
    id: SessionId,
    state: enum { absent, written, earlier },

    fn init(allocator: std.mem.Allocator, sessions_root: []const u8, id: SessionId) DeletionMarker {
        return .{
            .allocator = allocator,
            .sessions_root = sessions_root,
            .id = id,
            .state = if (recordedDeletion(sessions_root, id.asSlice()) == .named) .earlier else .absent,
        };
    }

    fn write(self: *DeletionMarker) DeleteError!void {
        if (self.state != .absent) return;
        const path = try self.pathZ();
        defer self.allocator.free(path);
        const record = std.json.Stringify.valueAlloc(self.allocator, DeletionRecord{
            .session_id = self.id.asSlice(),
            .deleted_at_ms = std.math.cast(i64, @divFloor(util_time.nowWallNs(), std.time.ns_per_ms)) orelse 0,
        }, .{}) catch return error.OutOfMemory;
        defer self.allocator.free(record);
        writeRecord(self.allocator, path, record) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            log.warn("transcript", "session {s} was not deleted: no deletion marker could be written ({s})", .{ self.id.asSlice(), @errorName(err) });
            return if (err == error.NoSpace) error.NoSpace else error.DeleteFailed;
        };
        self.state = .written;
    }

    fn writeRecord(allocator: std.mem.Allocator, path: [:0]const u8, record: []const u8) !void {
        const room: MarkerRoom = if (@import("builtin").is_test) testing_hooks.marker_room else .record;
        util_fs.mkdirParents(std.fs.path.dirname(path).?) catch return if (pfs.lastErrnoIsNoSpace()) error.NoSpace else error.WriteFailed;
        const written: anyerror!void = if (room == .record) util_fs.writeAtomicPrivate(allocator, path, record) else error.NoSpace;
        written catch |err| {
            if (err != error.NoSpace or room == .nothing) return err;
            const empty = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOFOLLOW = true }, @as(std.c.mode_t, 0o600));
            if (empty < 0) return error.NoSpace;
            pfs.close(empty);
        };
    }

    fn withdraw(self: *DeletionMarker) void {
        if (self.state != .written) return;
        self.state = .absent;
        const path = self.pathZ() catch return;
        defer self.allocator.free(path);
        pfs.unlinkPath(path.ptr) catch |err|
            log.warn("transcript", "session {s} was not deleted and keeps its deletion marker: {s}", .{ self.id.asSlice(), @errorName(err) });
    }

    fn pathZ(self: *const DeletionMarker) error{OutOfMemory}![:0]u8 {
        return std.fmt.allocPrintSentinel(self.allocator, "{s}/" ++ DELETED_MARKERS_DIR ++ "/{s}", .{ self.sessions_root, self.id.asSlice() }, 0);
    }
};

pub const DeleteOutcome = struct {
    legacy_retained: ?[]u8 = null,

    pub fn deinit(self: *DeleteOutcome, allocator: std.mem.Allocator) void {
        if (self.legacy_retained) |p| allocator.free(p);
        self.legacy_retained = null;
    }
};

pub fn deleteSession(
    allocator: std.mem.Allocator,
    state_root: StateRoot,
    cwd: []const u8,
    id: SessionId,
) DeleteError!void {
    var outcome = try deleteSessionEverywhere(allocator, state_root, null, cwd, id);
    outcome.deinit(allocator);
}

fn existingSessionDirs(
    allocator: std.mem.Allocator,
    root: StateRoot,
    hashes: *const CwdHashes,
    id: SessionId,
    out: *std.ArrayList([]u8),
    include_legacy_hashes: bool,
) error{OutOfMemory}!void {
    const canonical = try sessionDirForHash(allocator, root, hashes.canonical[0..], id);
    try appendIfPresent(allocator, out, canonical);
    if (!include_legacy_hashes) return;
    for (hashes.legacySlice()) |legacy_hash| {
        const legacy = try sessionDirForHash(allocator, root, legacy_hash[0..], id);
        try appendIfPresent(allocator, out, legacy);
    }
}

fn appendIfPresent(allocator: std.mem.Allocator, out: *std.ArrayList([]u8), dir: []u8) error{OutOfMemory}!void {
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const dir_z = std.fmt.bufPrintZ(&path_buf, "{s}", .{dir}) catch {
        allocator.free(dir);
        return;
    };
    _ = pfs.statNoFollow(dir_z.ptr) catch |err| switch (err) {
        error.NotFound => {
            allocator.free(dir);
            return;
        },
        error.Unavailable => {},
    };
    for (out.items) |existing| if (std.mem.eql(u8, existing, dir)) {
        allocator.free(dir);
        return;
    };
    errdefer allocator.free(dir);
    try out.append(allocator, dir);
}

fn sessionLockHeldElsewhere(dir: []const u8) bool {
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const lock_z = std.fmt.bufPrintZ(&path_buf, "{s}/{s}", .{ dir, session_lock.FILE_NAME }) catch return false;
    const fd = pfs.openReadSharedNoFollow(lock_z.ptr);
    if (fd < 0) return false;
    defer pfs.close(fd);
    pfs.tryLockShared(fd) catch |err| return err == error.WouldBlock;
    pfs.unlock(fd);
    return false;
}

pub const ExpectedContent = struct {
    id: ContentId,
    found: *ContentId,
};

pub fn deleteSessionEverywhere(
    allocator: std.mem.Allocator,
    sessions_root: StateRoot,
    legacy_root: ?StateRoot,
    cwd: []const u8,
    id: SessionId,
) DeleteError!DeleteOutcome {
    return deleteSessionIfUnchanged(allocator, sessions_root, legacy_root, cwd, id, null);
}

pub fn hasAnySessionCopyForHashes(
    allocator: std.mem.Allocator,
    sessions_root: StateRoot,
    legacy_root: ?StateRoot,
    hashes: CwdHashes,
    id: SessionId,
) error{OutOfMemory}!bool {
    var dirs: std.ArrayList([]u8) = .empty;
    defer {
        for (dirs.items) |d| allocator.free(d);
        dirs.deinit(allocator);
    }
    try existingSessionDirs(allocator, sessions_root, &hashes, id, &dirs, true);
    if (dirs.items.len > 0) return true;
    const legacy_distinct = if (legacy_root) |lr| lr.path.len > 0 and !std.mem.eql(u8, lr.path, sessions_root.path) else false;
    if (legacy_distinct) {
        try existingSessionDirs(allocator, legacy_root.?, &hashes, id, &dirs, true);
        if (dirs.items.len > 0) return true;
    }
    return false;
}

pub fn deleteSessionIfUnchangedForHashes(
    allocator: std.mem.Allocator,
    sessions_root: StateRoot,
    legacy_root: ?StateRoot,
    hashes: CwdHashes,
    id: SessionId,
    expected: ?ExpectedContent,
) DeleteError!DeleteOutcome {
    var shared_dirs: std.ArrayList([]u8) = .empty;
    defer {
        for (shared_dirs.items) |d| allocator.free(d);
        shared_dirs.deinit(allocator);
    }
    var legacy_dirs: std.ArrayList([]u8) = .empty;
    defer {
        for (legacy_dirs.items) |d| allocator.free(d);
        legacy_dirs.deinit(allocator);
    }
    var marker: DeletionMarker = .init(allocator, sessions_root.path, id);
    try existingSessionDirs(allocator, sessions_root, &hashes, id, &shared_dirs, true);
    const legacy_distinct = if (legacy_root) |lr| lr.path.len > 0 and !std.mem.eql(u8, lr.path, sessions_root.path) else false;
    if (legacy_distinct) try existingSessionDirs(allocator, legacy_root.?, &hashes, id, &legacy_dirs, true);
    if (shared_dirs.items.len == 0 and legacy_dirs.items.len == 0) return error.NotFound;
    const shown = try resolveExistingSessionDirForHashes(allocator, sessions_root, legacy_root, hashes, id);
    defer if (shown) |found| found.deinit(allocator);
    if (shown == null) {
        if (expected != null) return if (anyIsNoDirectory(&.{ shared_dirs.items, legacy_dirs.items })) error.NotDirectory else error.NotFound;
        if (marker.state != .absent) return removeHiddenCopies(
            allocator,
            &.{ shared_dirs.items, legacy_dirs.items },
            id,
            if (legacy_distinct) if (legacy_root) |lr| lr.path else null else null,
        );
    }
    for (legacy_dirs.items) |dir| {
        if (session_handoff.isReservedForOther(dir, &.{})) return error.HandoffInProgress;
        if (sessionLockHeldElsewhere(dir)) return error.SessionOpen;
    }
    if (expected) |wanted|
        return .{ .legacy_retained = try deleteUnchangedCopies(allocator, shown.?.path, &.{ shared_dirs.items, legacy_dirs.items }, id, wanted, &marker) };

    var retained: ?[]u8 = null;
    errdefer if (retained) |p| allocator.free(p);
    var removed = false;
    for ([_][]const []u8{ shared_dirs.items, legacy_dirs.items }, [_]bool{ true, false }) |dirs, shared| for (dirs) |dir| {
        if (Removal.begin(allocator, dir, id)) |begun| {
            var removal = begun;
            defer removal.deinit();
            try marker.write();
            if (removal.commit()) {
                removed = true;
                continue;
            } else |err| if (shared and !removed) {
                marker.withdraw();
                return err;
            }
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotFound => continue,
            error.SessionOpen, error.HandoffInProgress => if (!removed) return err,
            else => if (shared and !removed) return err,
        }
        try marker.write();
        if (retained == null) retained = try allocator.dupe(u8, dir);
    };
    if (legacy_distinct and removed and retained == null) {
        if (legacy_root) |lr| removeLegacyAgentcoreBlobs(allocator, lr.path, id);
    }
    return .{ .legacy_retained = retained };
}

pub fn deleteSessionIfUnchanged(
    allocator: std.mem.Allocator,
    sessions_root: StateRoot,
    legacy_root: ?StateRoot,
    cwd: []const u8,
    id: SessionId,
    expected: ?ExpectedContent,
) DeleteError!DeleteOutcome {
    const hashes = try sessionCwdHashes(allocator, cwd);
    return deleteSessionIfUnchangedForHashes(allocator, sessions_root, legacy_root, hashes, id, expected);
}

fn trimLegacyRoot(path: []const u8) ?[]const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/\\");
    if (trimmed.len == 0) return null;
    if (trimmed.len == 2 and trimmed[1] == ':') return null;
    return trimmed;
}

fn canRemoveLegacyAgentcoreBlobs(legacy_root: []const u8, id: SessionId) bool {
    const root = trimLegacyRoot(legacy_root) orelse return false;
    var projects_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const root_z = std.fmt.bufPrintZ(&projects_buf, "{s}", .{root}) catch return false;
    switch (pfs.presence(root_z.ptr)) {
        .absent, .unknown => return false,
        .present => {},
    }

    const projects_z = std.fmt.bufPrintZ(&projects_buf, "{s}/projects", .{root}) catch return false;
    const projects_st = pfs.statNoFollow(projects_z.ptr) catch |err| switch (err) {
        error.NotFound => return true,
        error.Unavailable => return false,
    };
    if (projects_st.kind != .directory) return false;

    var iter = pdir.open(projects_z.ptr) orelse return false;
    defer pdir.close(&iter);
    var proj_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    var sess_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    while (pdir.next(&iter)) |entry| {
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        const proj_z = std.fmt.bufPrintZ(&proj_buf, "{s}/{s}", .{ projects_z, entry.name }) catch return false;
        const st = pfs.statNoFollow(proj_z.ptr) catch |err| switch (err) {
            error.NotFound => continue,
            error.Unavailable => return false,
        };
        if (st.kind == .symlink) return false;
        if (st.kind != .directory) continue;
        const sess_z = std.fmt.bufPrintZ(&sess_buf, "{s}/{s}", .{ proj_z, id.asSlice() }) catch return false;
        if (pfs.statNoFollow(sess_z.ptr)) |_| {
            return false;
        } else |err| switch (err) {
            error.NotFound => {},
            error.Unavailable => return false,
        }
    }
    if (pdir.cutShort(&iter)) return false;
    return true;
}

fn removeLegacyAgentcoreBlobs(allocator: std.mem.Allocator, legacy_root: []const u8, id: SessionId) void {
    const root = trimLegacyRoot(legacy_root) orelse return;
    if (!canRemoveLegacyAgentcoreBlobs(root, id)) return;

    const agentcore_z = std.fmt.allocPrintSentinel(allocator, "{s}/agentcore", .{root}, 0) catch return;
    defer allocator.free(agentcore_z);
    const agentcore_st = pfs.statNoFollow(agentcore_z.ptr) catch return;
    if (agentcore_st.kind != .directory) return;

    const sessions_z = std.fmt.allocPrintSentinel(allocator, "{s}/sessions", .{agentcore_z}, 0) catch return;
    defer allocator.free(sessions_z);
    const sessions_st = pfs.statNoFollow(sessions_z.ptr) catch return;
    if (sessions_st.kind != .directory) return;

    const blob_dir_z = std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ sessions_z, id.asSlice() }, 0) catch return;
    defer allocator.free(blob_dir_z);
    const st = pfs.statNoFollow(blob_dir_z.ptr) catch return;
    if (st.kind != .directory) return;
    util_fs.removeTreeNoFollow(allocator, blob_dir_z, .{ .max_depth = 16 }) catch {};
}

fn anyIsNoDirectory(dirs: []const []const []u8) bool {
    for (dirs) |group| for (group) |dir| {
        var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const dir_z = std.fmt.bufPrintZ(&path_buf, "{s}", .{dir}) catch continue;
        const found = pfs.statNoFollow(dir_z.ptr) catch continue;
        if (found.kind != .directory) return true;
    };
    return false;
}

fn removeHiddenCopies(
    allocator: std.mem.Allocator,
    dirs: []const []const []u8,
    id: SessionId,
    legacy_blob_root: ?[]const u8,
) DeleteError!DeleteOutcome {
    var removed = false;
    var retained: ?[]u8 = null;
    errdefer if (retained) |p| allocator.free(p);
    for (dirs, 0..) |group, group_idx| for (group) |dir| {
        deleteSessionDir(allocator, dir, id) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (err == error.NotFound) continue;
            if (group_idx == 1 and retained == null) retained = try allocator.dupe(u8, dir);
            continue;
        };
        removed = true;
    };
    if (removed and retained == null) {
        if (legacy_blob_root) |root| removeLegacyAgentcoreBlobs(allocator, root, id);
    }
    return if (removed) .{ .legacy_retained = retained } else error.NotFound;
}

fn deleteUnchangedCopies(
    allocator: std.mem.Allocator,
    shown_dir: []const u8,
    dirs: []const []const []u8,
    id: SessionId,
    wanted: ExpectedContent,
    marker: *DeletionMarker,
) DeleteError!?[]u8 {
    var shown = try Removal.begin(allocator, shown_dir, id);
    defer shown.deinit();
    var others: std.ArrayList(OtherCopy) = .empty;
    defer {
        for (others.items) |*other| other.deinit();
        others.deinit(allocator);
    }
    for (dirs) |group| for (group) |dir| {
        if (isSameDirectory(dir, shown_dir)) continue;
        try others.ensureUnusedCapacity(allocator, 1);
        others.appendAssumeCapacity(OtherCopy.begin(allocator, dir, id) catch |err| switch (err) {
            error.NotFound => continue,
            else => return err,
        });
    };

    const kept_claim = shown.claim();
    var kept = try inspectForRemoval(allocator, &kept_claim);
    defer kept.deinit(allocator);
    wanted.found.* = switch (kept) {
        .absent => .none,
        .present => |present| present.saved.content,
    };
    if (!wanted.found.eql(wanted.id)) return error.ContentChanged;
    if (others.items.len > 0) {
        const text: []const u8 = if (kept == .absent) "" else kept_claim.readTranscript() catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else error.DeleteFailed;
        defer allocator.free(text);
        for (others.items) |*other| if (!try other.isStartOf(allocator, text, &kept)) return error.ContentChanged;
    }

    try marker.write();
    shown.commit() catch |err| {
        marker.withdraw();
        return err;
    };
    var left: ?[]const u8 = null;
    for (others.items) |*other| other.commit() catch {
        if (left == null) left = other.dir();
    };
    return if (left) |dir| try allocator.dupe(u8, dir) else null;
}

fn isSameDirectory(a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    var a_buf: [std.fs.max_path_bytes]u8 = undefined;
    var b_buf: [std.fs.max_path_bytes]u8 = undefined;
    const a_z = std.fmt.bufPrintZ(&path_buf, "{s}", .{a}) catch return false;
    const a_final = pfs.finalPathAnyVolume(a_z.ptr, &a_buf) orelse return false;
    const b_z = std.fmt.bufPrintZ(&path_buf, "{s}", .{b}) catch return false;
    const b_final = pfs.finalPathAnyVolume(b_z.ptr, &b_buf) orelse return false;
    return std.mem.eql(u8, a_final, b_final);
}

fn inspectForRemoval(allocator: std.mem.Allocator, claim: *const Claim) error{ OutOfMemory, DeleteFailed }!Inspected {
    return claim.inspect(allocator) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else error.DeleteFailed;
}

const OtherCopy = union(enum) {
    held: Removal,
    unwritable: []const u8,

    fn begin(allocator: std.mem.Allocator, session_dir: []const u8, id: SessionId) DeleteError!OtherCopy {
        return .{ .held = Removal.begin(allocator, session_dir, id) catch |err| switch (err) {
            error.AccessDenied => return .{ .unwritable = session_dir },
            else => return err,
        } };
    }

    fn deinit(self: *OtherCopy) void {
        switch (self.*) {
            .held => |*removal| removal.deinit(),
            .unwritable => {},
        }
    }

    fn dir(self: *const OtherCopy) []const u8 {
        return switch (self.*) {
            .held => |*removal| removal.dir,
            .unwritable => |path| path,
        };
    }

    fn commit(self: *OtherCopy) DeleteError!void {
        return switch (self.*) {
            .held => |*removal| removal.commit(),
            .unwritable => error.AccessDenied,
        };
    }

    fn isStartOf(self: *const OtherCopy, allocator: std.mem.Allocator, kept_text: []const u8, kept: *const Inspected) DeleteError!bool {
        const claim: Claim = switch (self.*) {
            .held => |*removal| removal.claim(),
            .unwritable => |path| .{ .allocator = allocator, .dir = path, .lock = .{} },
        };
        var inspected = try inspectForRemoval(allocator, &claim);
        defer inspected.deinit(allocator);
        const other = switch (inspected) {
            .absent => return true,
            .present => |*present| present,
        };
        const earlier = switch (other.saved.content) {
            .none => return true,
            .version => |known| known,
        };
        const whole = switch (kept.*) {
            .absent => return false,
            .present => |*present| present,
        };
        return startsWithVersion(kept_text, earlier) and compactionIsKept(&other.conversation, &whole.conversation);
    }
};

fn compactionIsKept(earlier: *const Conversation, later: *const Conversation) bool {
    if (earlier.compact_boundary == 0 and earlier.compact_summary == null) return true;
    if (later.compact_boundary > earlier.compact_boundary) return true;
    return std.mem.eql(
        u8,
        &content_id.compactionDigest(earlier.compact_boundary, earlier.compact_summary),
        &content_id.compactionDigest(later.compact_boundary, later.compact_summary),
    );
}

pub fn deleteSessionDir(allocator: std.mem.Allocator, dir: []const u8, id: SessionId) DeleteError!void {
    var removal = try Removal.begin(allocator, dir, id);
    defer removal.deinit();
    try removal.commit();
}

pub fn withdrawUnopenedCopy(allocator: std.mem.Allocator, dir: []const u8, id: SessionId) DeleteError!void {
    var removal = try Removal.begin(allocator, dir, id);
    defer removal.deinit();
    if (!removal.writer_lock.created) return error.SessionOpen;
    try removal.commit();
}

pub fn deleteSessionDirIf(
    allocator: std.mem.Allocator,
    dir: []const u8,
    id: SessionId,
    condition: *const fn (session_dir: []const u8) bool,
) DeleteError!bool {
    var removal = try Removal.begin(allocator, dir, id);
    defer removal.deinit();
    if (!condition(dir)) return false;
    try removal.commit();
    return true;
}

const Removal = struct {
    allocator: std.mem.Allocator,
    dir: []const u8,
    dir_z: [:0]u8,
    tomb: [:0]u8,
    lock: file_lock.Lock,
    writer_lock: session_lock.RemovalLock,
    lease: run_journal.RemovalLease,

    fn begin(allocator: std.mem.Allocator, dir: []const u8, id: SessionId) DeleteError!Removal {
        const dir_z = try allocator.dupeZ(u8, dir);
        errdefer allocator.free(dir_z);

        const st = pfs.statNoFollow(dir_z.ptr) catch |err| return switch (err) {
            error.NotFound => error.NotFound,
            error.Unavailable => if (isAccessErrno()) error.AccessDenied else error.DeleteFailed,
        };
        if (st.kind != .directory) return error.NotDirectory;

        var lock_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const lock_path = std.fmt.bufPrint(&lock_buf, "{s}/transcript.jsonl", .{dir}) catch return error.PathTooLong;
        var lock = file_lock.acquire(lock_path, .{}) catch |err| return switch (err) {
            error.NoParentDir => error.NotFound,
            error.AccessDenied => error.AccessDenied,
            error.LockBusy => error.LockBusy,
            error.PathTooLong => error.PathTooLong,
            error.NoSpace => error.NoSpace,
        };
        errdefer lock.release();

        const parent = std.fs.path.dirname(dir) orelse return error.DeleteFailed;
        const tomb = try std.fmt.allocPrintSentinel(allocator, "{s}/.{s}" ++ tombstone_infix ++ "{s}", .{ parent, id.asSlice(), genSessionId().asSlice() }, 0);
        errdefer allocator.free(tomb);

        var writer_lock = session_lock.RemovalLock.acquireForRemoval(allocator, dir) catch |err| return switch (err) {
            error.SessionAlreadyOpen => error.SessionOpen,
            error.HandoffInProgress => error.HandoffInProgress,
            error.NoParentDir => error.NotFound,
            error.AccessDenied => error.AccessDenied,
            error.PathTooLong => error.PathTooLong,
            error.OutOfMemory => error.OutOfMemory,
            error.SessionLockFailed => error.DeleteFailed,
        };
        errdefer writer_lock.deinit();

        const lease = run_journal.holdForRemoval(allocator, dir) catch |err| return switch (err) {
            error.JournalBusy => error.SessionOpen,
            error.NameTooLong => error.PathTooLong,
            error.OutOfMemory => error.OutOfMemory,
            else => error.DeleteFailed,
        };
        return .{
            .allocator = allocator,
            .dir = dir,
            .dir_z = dir_z,
            .tomb = tomb,
            .lock = lock,
            .writer_lock = writer_lock,
            .lease = lease,
        };
    }

    fn deinit(self: *Removal) void {
        self.lease.deinit();
        self.writer_lock.deinit();
        self.allocator.free(self.tomb);
        self.lock.release();
        self.allocator.free(self.dir_z);
    }

    fn claim(self: *const Removal) Claim {
        return .{ .allocator = self.allocator, .dir = self.dir, .lock = self.lock };
    }

    const RENAME_ATTEMPTS = 20;
    const RENAME_RETRY_MS = 50;

    fn moveAside(self: *const Removal) DeleteError!void {
        const before = self.savedState();
        var attempt: usize = 0;
        while (true) : (attempt += 1) {
            if (self.renameOnce()) return;
            const transient = pfs.isWindowsTransientFileError(false) or
                (@import("builtin").is_test and testing_hooks.rename_refusals != null);
            if (!transient or attempt + 1 >= RENAME_ATTEMPTS) return error.DeleteFailed;
            util_time.sleepMs(RENAME_RETRY_MS);
            if (!std.meta.eql(before, self.savedState())) return error.DeleteFailed;
        }
    }

    fn renameOnce(self: *const Removal) bool {
        if (@import("builtin").is_test) if (testing_hooks.rename_refusals) |*left| if (left.* > 0) {
            left.* -= 1;
            if (testing_hooks.on_rename_refusal) |hook| hook(self.dir);
            return false;
        };
        return pfs.renameReplace(self.dir_z.ptr, self.tomb.ptr) == 0;
    }

    const SavedState = [2]?struct { size: u64, modified_ns: i128, inode: u64 };

    fn savedState(self: *const Removal) SavedState {
        var state: SavedState = .{ null, null };
        for ([_][]const u8{ "transcript.jsonl", "meta.json" }, &state) |name, *slot| {
            var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
            const path = std.fmt.bufPrintZ(&buf, "{s}/{s}", .{ self.dir, name }) catch continue;
            const st = pfs.statNoFollow(path.ptr) catch continue;
            slot.* = .{ .size = st.size, .modified_ns = st.modified_ns, .inode = st.inode };
        }
        return state;
    }

    fn commit(self: *Removal) DeleteError!void {
        if (@import("builtin").os.tag == .windows) {
            self.lease.giveUp();
            self.writer_lock.giveUp();
        }
        if (@import("builtin").is_test) if (testing_hooks.before_rename) |hook| hook(self.dir, self.tomb);
        try self.moveAside();
        self.lease.close();
        self.writer_lock.disown();
        self.lock.disown();

        removeTombstones(self.allocator, std.fs.path.dirname(self.dir).?);
    }
};

fn removeTombstones(allocator: std.mem.Allocator, project_dir: []const u8) void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var names = std.ArrayList([]const u8).empty;
    {
        const project_z = arena.dupeZ(u8, project_dir) catch return;
        var it = pdir.open(project_z.ptr) orelse return;
        defer pdir.close(&it);
        while (pdir.next(&it)) |ent| {
            if (!isTombstoneName(ent.name)) continue;
            names.append(arena, arena.dupe(u8, ent.name) catch return) catch return;
        }
    }
    for (names.items) |name| {
        const path = std.fmt.allocPrint(arena, "{s}/{s}", .{ project_dir, name }) catch return;
        util_fs.removeTreeNoFollow(allocator, path, .{ .max_depth = std.math.maxInt(u32) }) catch |err|
            log.warn("transcript", "deleted session left {s} behind; the next delete in this project retries it: {s}", .{ path, @errorName(err) });
    }
}

// ============================================================================
// Tests
// ============================================================================

test "SessionId format" {
    const id = genSessionId();
    try std.testing.expect(id.bytes.len == 24);
    // 全部是 hex 字符
    for (id.bytes) |c| {
        try std.testing.expect((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'));
    }
}

test "hashCwd deterministic" {
    const a = hashCwd("/home/user/project");
    const b = hashCwd("/home/user/project");
    try std.testing.expectEqualSlices(u8, &a, &b);
    const c = hashCwd("/other");
    try std.testing.expect(!std.mem.eql(u8, &a, &c));
}

test "a flush replaces meta.json while a session reader still holds it open, and that reader keeps the bytes it opened" {
    const a = std.testing.allocator;
    const tmp_home = blk_home: {
        var tmp_buf: [512]u8 = undefined;
        break :blk_home try std.fmt.allocPrint(a, "{s}/cc-zig-transcript-held-meta-{d}", .{ @import("metacodes-base").tools.test_tmp.dir(&tmp_buf), util_time.nowMs() });
    };
    defer {
        util_fs.testing.rmrfBestEffort(tmp_home);
        a.free(tmp_home);
    }
    var writer = try Writer.init(a, "/dummy/cwd", .{ .path = tmp_home }, "claude-sonnet-4-20250514", genSessionId());
    defer writer.deinit();
    var conv = Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "hello");
    try std.testing.expectEqual(FlushOutcome.written, writer.flushWithOutcome(&conv));
    const opened = try readMetaForTest(a, writer.dir);
    defer a.free(opened);

    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&path_buf, "{s}/meta.json", .{writer.dir});
    const reader = openSessionFile(path.ptr);
    try std.testing.expect(reader >= 0);
    defer pfs.close(reader);
    try conv.appendText(.assistant, "hi there");
    try std.testing.expectEqual(FlushOutcome.written, writer.flushWithOutcome(&conv));

    var held: std.ArrayList(u8) = .empty;
    defer held.deinit(a);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = pfs.read(reader, &buf);
        try std.testing.expect(n >= 0);
        if (n == 0) break;
        try held.appendSlice(a, buf[0..@intCast(n)]);
    }
    try std.testing.expectEqualStrings(opened, held.items);
    const landed = try readMetaForTest(a, writer.dir);
    defer a.free(landed);
    try std.testing.expect(!std.mem.eql(u8, opened, landed));
}

const TitleBesideModelSwitch = struct {
    writer: Writer,
    dir_tmp: std.testing.TmpDir,
    names: [2][8]u8 = .{ "model-a1".*, "model-b2".* },
    titled: ?MetaMutationError!bool = null,
    switched: std.atomic.Value(bool) = .init(false),
    title_thread: ?std.Thread = null,
    switch_thread: ?std.Thread = null,

    var current: *TitleBesideModelSwitch = undefined;
    var in_the_write: std.atomic.Value(bool) = .init(false);
    var go_on: std.atomic.Value(bool) = .init(false);

    const WAIT_MS = 30_000;
    const STAYS_BLOCKED_MS = 200;
    const GONE: u8 = '?';

    fn init(self: *TitleBesideModelSwitch, meta: []const u8) !void {
        const a = std.testing.allocator;
        self.* = .{ .writer = undefined, .dir_tmp = std.testing.tmpDir(.{}) };
        errdefer self.dir_tmp.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = root_buf[0..try self.dir_tmp.dir.realPath(std.testing.io, &root_buf)];
        self.writer = try Writer.init(a, "/dummy/cwd", .{ .path = root }, &self.names[0], genSessionId());
        errdefer self.writer.deinit();
        const path = try std.fmt.allocPrint(a, "{s}/meta.json", .{self.writer.dir});
        defer a.free(path);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = meta });
        current = self;
        in_the_write.store(false, .release);
        go_on.store(false, .release);
    }

    fn deinit(self: *TitleBesideModelSwitch) void {
        self.writer.deinit();
        self.dir_tmp.cleanup();
    }

    fn becomes(flag: *std.atomic.Value(bool), limit_ms: i64) bool {
        const until = util_time.nowMs() + limit_ms;
        while (!flag.load(.acquire)) {
            if (util_time.nowMs() >= until) return false;
            util_time.sleepMs(5);
        }
        return true;
    }

    fn title(self: *TitleBesideModelSwitch) void {
        self.titled = self.writer.writeAutoTitle("a title");
    }

    fn switchModel(self: *TitleBesideModelSwitch) void {
        self.writer.setModel(&self.names[1]);
        @memset(&self.names[0], GONE);
        self.switched.store(true, .release);
    }

    fn holdTheWrite() void {
        in_the_write.store(true, .release);
        _ = becomes(&go_on, WAIT_MS);
    }

    fn writtenModel(self: *TitleBesideModelSwitch, arena: std.mem.Allocator) ![]const u8 {
        const bytes = try readMetaBytes(self.writer.dir, arena);
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
        try std.testing.expectEqualStrings("a title", parsed.object.get("auto_title").?.string);
        return parsed.object.get("model").?.string;
    }
};

test "switching the model while a title is being written waits for the write, and the next save names the new model" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var beside: TitleBesideModelSwitch = undefined;
    try beside.init("{\"format_version\":1,\"model\":\"model-a1\",\"message_count\":1,\"title_guess\":\"t\"}\n");
    defer beside.deinit();
    testing_hooks.while_writing_meta = TitleBesideModelSwitch.holdTheWrite;
    defer testing_hooks.while_writing_meta = null;
    const title_thread = try std.Thread.spawn(.{}, TitleBesideModelSwitch.title, .{&beside});
    const writing = TitleBesideModelSwitch.becomes(&TitleBesideModelSwitch.in_the_write, TitleBesideModelSwitch.WAIT_MS);
    const switch_thread = try std.Thread.spawn(.{}, TitleBesideModelSwitch.switchModel, .{&beside});
    const waited = !TitleBesideModelSwitch.becomes(&beside.switched, TitleBesideModelSwitch.STAYS_BLOCKED_MS);
    TitleBesideModelSwitch.go_on.store(true, .release);
    title_thread.join();
    switch_thread.join();
    testing_hooks.while_writing_meta = null;
    try std.testing.expect(writing);
    try std.testing.expect(waited);
    try std.testing.expect(try beside.titled.?);
    try std.testing.expectEqualStrings("model-a1", try beside.writtenModel(arena_state.allocator()));

    var conv = Conversation.init(std.testing.allocator);
    defer conv.deinit();
    try conv.appendText(.user, "after the switch");
    try std.testing.expectEqual(FlushOutcome.written, beside.writer.flushWithOutcome(&conv));
    try std.testing.expectEqualStrings("model-b2", try beside.writtenModel(arena_state.allocator()));
}

test "a title written into a meta.json without a model never names one that a switch has already freed" {
    const Pausing = struct {
        inner: std.mem.Allocator,
        paused: bool = false,

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
        }

        fn switchDuringTheRead(beside: *TitleBesideModelSwitch) void {
            beside.switch_thread = std.Thread.spawn(.{}, TitleBesideModelSwitch.switchModel, .{beside}) catch return;
            _ = TitleBesideModelSwitch.becomes(&beside.switched, TitleBesideModelSwitch.STAYS_BLOCKED_MS);
        }

        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (!self.paused) {
                self.paused = true;
                switchDuringTheRead(TitleBesideModelSwitch.current);
            }
            return self.inner.rawAlloc(len, alignment, ret_addr);
        }

        fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.inner.rawResize(memory, alignment, new_len, ret_addr);
        }

        fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.inner.rawRemap(memory, alignment, new_len, ret_addr);
        }

        fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.inner.rawFree(memory, alignment, ret_addr);
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var beside: TitleBesideModelSwitch = undefined;
    try beside.init("{\"format_version\":1,\"message_count\":1,\"title_guess\":\"t\"}\n");
    defer beside.deinit();
    var pausing: Pausing = .{ .inner = std.testing.allocator };
    beside.writer.allocator = pausing.allocator();
    beside.title();
    beside.writer.allocator = std.testing.allocator;
    try std.testing.expect(pausing.paused);
    const switch_thread = beside.switch_thread orelse return error.ModelNeverSwitched;
    switch_thread.join();
    try std.testing.expect(try beside.titled.?);
    try std.testing.expectEqualStrings("model-a1", try beside.writtenModel(arena_state.allocator()));
    try std.testing.expectEqualStrings("model-b2", beside.writer.model);
}

const SaveMoment = enum { appending, rewriting, writing_meta };

fn expectSavedWhileAProgramRuns(moment: SaveMoment) !void {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const Child = @import("platform").test_support.InheritingChild;
    const Started = struct {
        var child: ?Child = null;

        fn start() void {
            if (child == null) child = Child.start() catch null;
        }

        fn write(fd: pfs.Fd, bytes: []const u8) error{ NoSpace, WriteFailed }!void {
            start();
            if (!pfs.writeAll(fd, bytes)) return error.WriteFailed;
        }

        fn stop() void {
            if (child) |*running| running.stop();
            child = null;
        }
    };
    var step: []const u8 = "the first save";
    errdefer std.debug.print("a program started while {s}, failed at: {s}\n", .{ @tagName(moment), step });
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    var writer = try Writer.init(a, "/dummy/cwd", .{ .path = root }, "m", genSessionId());
    defer writer.deinit();
    var conv = Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "turn one");
    try std.testing.expectEqual(FlushOutcome.written, writer.flushWithOutcome(&conv));

    step = "the save it is started in";
    defer Started.stop();
    switch (moment) {
        .appending, .rewriting => testing_hooks.write = Started.write,
        .writing_meta => testing_hooks.while_writing_meta = Started.start,
    }
    defer {
        testing_hooks.write = null;
        testing_hooks.while_writing_meta = null;
    }
    try conv.appendText(.assistant, "turn two");
    if (moment == .rewriting) writer.rewriteOnNextFlush();
    try std.testing.expectEqual(FlushOutcome.written, writer.flushWithOutcome(&conv));
    testing_hooks.write = null;
    testing_hooks.while_writing_meta = null;
    try std.testing.expect(Started.child != null);

    step = "replacing the whole file afterwards";
    try conv.appendText(.user, "turn three");
    writer.rewriteOnNextFlush();
    try std.testing.expectEqual(FlushOutcome.written, writer.flushWithOutcome(&conv));
    step = "adding a turn afterwards";
    try conv.appendText(.assistant, "turn four");
    try std.testing.expectEqual(FlushOutcome.written, writer.flushWithOutcome(&conv));
    step = "reading it back";
    try std.testing.expect(Started.child.?.isRunning());
    const saved = try readFileForTest(a, writer.dir, "transcript.jsonl");
    defer a.free(saved);
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, saved, "\n"));
    for ([_][]const u8{ "turn one", "turn two", "turn three", "turn four" }) |turn| try std.testing.expect(std.mem.indexOf(u8, saved, turn) != null);
    std.debug.print("ran on Windows: a program started while {s} does not keep the conversation from being saved\n", .{@tagName(moment)});
}

test "a program started while a turn is being added does not keep the conversation from being saved" {
    try expectSavedWhileAProgramRuns(.appending);
}

test "a program started while the conversation is being rewritten does not keep it from being saved" {
    try expectSavedWhileAProgramRuns(.rewriting);
}

test "a program started while meta.json is being written does not keep the conversation from being saved" {
    try expectSavedWhileAProgramRuns(.writing_meta);
}

test "write then load roundtrip" {
    const a = std.testing.allocator;
    // 用 /tmp 模拟 HOME
    const tmp_home = blk_home: {
        var _tb: [512]u8 = undefined;
        break :blk_home try std.fmt.allocPrint(a, "{s}/cc-zig-transcript-test-{d}", .{ @import("metacodes-base").tools.test_tmp.dir(&_tb), util_time.nowMs() });
    };
    defer {
        util_fs.testing.rmrfBestEffort(tmp_home);
        a.free(tmp_home);
    }

    var writer = try Writer.init(a, "/dummy/cwd", .{ .path = tmp_home }, "claude-sonnet-4-20250514", genSessionId());
    defer writer.deinit();

    var conv = Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "hello");
    try conv.appendText(.assistant, "hi there");

    writer.flush(&conv);

    // 再加一条
    try conv.appendText(.user, "follow up");
    writer.flush(&conv);

    // 重新加载到新 conversation 比较
    var conv2 = Conversation.init(a);
    defer conv2.deinit();
    try loadTranscript(&conv2, writer.dir, a);

    try std.testing.expect(conv2.len() == 3);
    try std.testing.expectEqualStrings("hello", conv2.messages.items[0].blocks[0].text);
    try std.testing.expectEqualStrings("hi there", conv2.messages.items[1].blocks[0].text);
    try std.testing.expectEqualStrings("follow up", conv2.messages.items[2].blocks[0].text);
}

test "a session holding values nested 300 levels deep writes, loads and keeps them byte for byte" {
    const a = std.testing.allocator;
    var home_buf: [512]u8 = undefined;
    const tmp_home = util_fs.testing.perPidDir(&home_buf, "cc-zig-transcript-deep");
    util_fs.testing.rmrfBestEffort(tmp_home);
    defer util_fs.testing.rmrfBestEffort(tmp_home);
    const deep_input = try json_depth.nested(a, "{\"command\":\"true\",\"x\":", 300, "}");
    defer a.free(deep_input);
    var writer = try Writer.init(a, "/dummy", .{ .path = tmp_home }, "m", genSessionId());
    defer writer.deinit();
    {
        var conv = Conversation.init(a);
        defer conv.deinit();
        try conv.appendText(.user, "go");
        const tu = try a.alloc(msg_mod.Block, 1);
        tu[0] = .{ .tool_use = .{ .id = try a.dupe(u8, "t1"), .name = try a.dupe(u8, "Bash"), .input = try a.dupe(u8, deep_input) } };
        try conv.append(.{ .role = .assistant, .blocks = tu });
        const blocks = try a.alloc(msg_mod.Block, 1);
        blocks[0] = .{ .tool_result = .{ .tool_use_id = try a.dupe(u8, "t1"), .content = try a.dupe(u8, deep_input), .is_error = true } };
        try conv.append(.{ .role = .user, .blocks = blocks });
        writer.flush(&conv);
    }
    var loaded = Conversation.init(a);
    defer loaded.deinit();
    try loadTranscript(&loaded, writer.dir, a);
    try std.testing.expectEqual(@as(usize, 3), loaded.messages.items.len);
    try std.testing.expectEqualStrings(deep_input, loaded.messages.items[1].blocks[0].tool_use.input);
    try std.testing.expectEqualStrings(deep_input, loaded.messages.items[2].blocks[0].tool_result.content);

    const deep_block = try json_depth.nested(a, "{\"role\":\"assistant\",\"blocks\":[{\"type\":\"citation\",\"source\":", 300, "}]}");
    defer a.free(deep_block);
    var parsed = try parseMessageLine(deep_block, a);
    defer parsed.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), parsed.blocks.len);
    try std.testing.expectEqualStrings(deep_block["{\"role\":\"assistant\",\"blocks\":[".len .. deep_block.len - 2], parsed.blocks[0].unknown);
}

test "mergeRefreshedMeta: a meta.json nested 300 levels deep is refused, not written back" {
    const a = std.testing.allocator;
    const deep = try json_depth.nested(a, "{\"title\":\"t\",\"x\":", 300, "}");
    defer a.free(deep);
    try std.testing.expectError(error.InvalidSharedMeta, mergeRefreshedMeta(a, "{\"title\":\"old\"}", deep, false));
    try std.testing.expectError(error.InvalidLegacyMeta, mergeRefreshedMeta(a, deep, "{\"title\":\"new\"}", false));
}

test "delivery watermark round-trip:消息级与块级 delivered 随 transcript 持久化,缺字段默认 false" {
    const a = std.testing.allocator;
    var home_buf: [512]u8 = undefined;
    const tmp_home = util_fs.testing.perPidDir(&home_buf, "cc-zig-transcript-delivered-rt");
    @import("metacodes-base").util.fs.testing.rmrfBestEffort(tmp_home);
    defer @import("metacodes-base").util.fs.testing.rmrfBestEffort(tmp_home);
    var writer = try Writer.init(a, "/dummy", .{ .path = tmp_home }, "m", genSessionId());
    defer writer.deinit();
    {
        var conv = Conversation.init(a);
        defer conv.deinit();
        const tu = try a.alloc(msg_mod.Block, 1);
        tu[0] = .{ .tool_use = .{ .id = try a.dupe(u8, "t1"), .name = try a.dupe(u8, "Read"), .input = try a.dupe(u8, "{}") } };
        try conv.append(.{ .role = .assistant, .blocks = tu });
        const blocks = try a.alloc(msg_mod.Block, 1);
        blocks[0] = .{ .tool_result = .{ .tool_use_id = try a.dupe(u8, "t1"), .content = try a.dupe(u8, "{\"type\":\"image\",\"media_type\":\"image/png\",\"data\":\"AAAA\"}"), .is_error = false } };
        try conv.append(.{ .role = .user, .blocks = blocks });
        conv.markDelivered(.{ .image_placeholder_ids = &.{} });
        try conv.appendText(.assistant, "seen"); // appended after the request: not delivered
        writer.flush(&conv);
    }
    var loaded = Conversation.init(a);
    defer loaded.deinit();
    try loadTranscript(&loaded, writer.dir, a);
    try std.testing.expectEqual(@as(usize, 3), loaded.messages.items.len);
    try std.testing.expect(loaded.messages.items[0].delivered);
    try std.testing.expect(loaded.messages.items[1].delivered);
    try std.testing.expect(loaded.messages.items[1].blocks[0].tool_result.delivered);
    try std.testing.expect(!loaded.messages.items[2].delivered);
    // A record without the field (older transcript) restores as undelivered.
    var legacy = try parseMessageLine("{\"role\":\"user\",\"blocks\":[{\"type\":\"tool_result\",\"tool_use_id\":\"x\",\"content\":\"c\"}]}", a);
    defer legacy.deinit(a);
    try std.testing.expect(!legacy.delivered);
    try std.testing.expect(!legacy.blocks[0].tool_result.delivered);
}

test "parseMessageLine: unknown block preserved verbatim while non-bool booleans fail" {
    const a = std.testing.allocator;
    var parsed = try parseMessageLine(
        "{\"role\":\"assistant\",\"blocks\":[{\"type\":\"citation\",\"source\":\"x\",\"score\":1.00}]}",
        a,
    );
    defer parsed.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), parsed.blocks.len);
    try std.testing.expectEqualStrings("{\"type\":\"citation\",\"source\":\"x\",\"score\":1.00}", parsed.blocks[0].unknown);
    try std.testing.expectError(error.InvalidTranscript, parseMessageLine(
        "{\"role\":\"user\",\"blocks\":[{\"type\":\"tool_result\",\"tool_use_id\":\"t\",\"content\":\"c\",\"is_error\":\"true\"}]}",
        a,
    ));
    try std.testing.expectError(error.InvalidTranscript, parseMessageLine(
        "{\"role\":\"user\",\"blocks\":[{\"type\":\"tool_result\",\"tool_use_id\":\"t\",\"content\":\"c\",\"delivered\":1}]}",
        a,
    ));
    try std.testing.expectError(error.InvalidTranscript, parseMessageLine(
        "{\"role\":\"user\",\"delivered\":\"yes\",\"blocks\":[{\"type\":\"text\",\"text\":\"hi\"}]}",
        a,
    ));
}

test "A:compact 投影状态 round-trip(flush 存 meta → load 恢复 boundary/summary)" {
    const a = std.testing.allocator;
    const tmp_home = blk_home: {
        var _tb: [512]u8 = undefined;
        break :blk_home try std.fmt.allocPrint(a, "{s}/cc-zig-transcript-compact-{d}", .{ @import("metacodes-base").tools.test_tmp.dir(&_tb), util_time.nowMs() });
    };
    defer {
        util_fs.testing.rmrfBestEffort(tmp_home);
        a.free(tmp_home);
    }
    var writer = try Writer.init(a, "/dummy/cwd", .{ .path = tmp_home }, "claude-sonnet", genSessionId());
    defer writer.deinit();

    var conv = Conversation.init(a);
    defer conv.deinit();
    var i: usize = 0;
    while (i < 5) : (i += 1) try conv.appendText(.user, "msg");
    // 直接设投影状态(不经 restoreCompactState 避免自证):boundary=3 + summary。
    conv.compact_boundary = 3;
    conv.compact_summary = try a.dupe(u8, "PROJECTED_SUMMARY_XYZ");

    writer.flush(&conv);

    // 全新 conversation 从盘恢复:全量消息重放 + 投影状态恢复。
    var conv2 = Conversation.init(a);
    defer conv2.deinit();
    try loadTranscript(&conv2, writer.dir, a);

    try std.testing.expectEqual(@as(usize, 5), conv2.len()); // 原始全量
    try std.testing.expectEqual(@as(usize, 3), conv2.compact_boundary); // 投影 boundary 恢复
    try std.testing.expect(conv2.compact_summary != null);
    try std.testing.expectEqualStrings("PROJECTED_SUMMARY_XYZ", conv2.compact_summary.?);
    try std.testing.expectEqual(@as(usize, 2), conv2.activeMessages().len); // 活跃窗口=最后 2
}

test "firstUserPromptExcerpt takes the earliest real user prompt of a resumed long or compacted session" {
    const a = std.testing.allocator;
    const tmp_home = blk_home: {
        var _tb: [512]u8 = undefined;
        break :blk_home try std.fmt.allocPrint(a, "{s}/cc-zig-transcript-first-prompt-{d}", .{ @import("metacodes-base").tools.test_tmp.dir(&_tb), util_time.nowMs() });
    };
    defer {
        util_fs.testing.rmrfBestEffort(tmp_home);
        a.free(tmp_home);
    }
    var writer = try Writer.init(a, "/dummy/cwd", .{ .path = tmp_home }, "claude-sonnet", genSessionId());
    defer writer.deinit();

    var conv = Conversation.init(a);
    defer conv.deinit();
    try conv.appendHostText("host injected line");
    try conv.appendText(.user, "investigate the build failure in CI");
    try conv.appendText(.assistant, "first answer");
    var i: usize = 0;
    while (i < 300) : (i += 1) {
        try conv.appendText(.user, "a later prompt");
        try conv.appendText(.assistant, "a later answer");
    }
    conv.compact_boundary = conv.len() - 4;
    conv.compact_summary = try a.dupe(u8, "SUMMARY_OF_EARLIER_TURNS");
    writer.flush(&conv);

    var resumed = Conversation.init(a);
    defer resumed.deinit();
    try loadTranscript(&resumed, writer.dir, a);
    try std.testing.expect(resumed.compact_boundary > 0);
    try std.testing.expect(resumed.activeMessages().len < resumed.len());
    try resumed.appendText(.user, "the prompt typed after resuming");

    const excerpt = (try firstUserPromptExcerpt(a, resumed.messages.items, 1_000)).?;
    defer a.free(excerpt);
    try std.testing.expectEqualStrings("investigate the build failure in CI", excerpt);
}

test "A:未压缩 session 兼容(meta 无投影字段 → boundary=0/summary=null,不崩)" {
    const a = std.testing.allocator;
    const tmp_home = blk_home: {
        var _tb: [512]u8 = undefined;
        break :blk_home try std.fmt.allocPrint(a, "{s}/cc-zig-transcript-nocompact-{d}", .{ @import("metacodes-base").tools.test_tmp.dir(&_tb), util_time.nowMs() });
    };
    defer {
        util_fs.testing.rmrfBestEffort(tmp_home);
        a.free(tmp_home);
    }
    var writer = try Writer.init(a, "/dummy/cwd", .{ .path = tmp_home }, "claude-sonnet", genSessionId());
    defer writer.deinit();

    var conv = Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "just chatting");
    try conv.appendText(.assistant, "ok");
    writer.flush(&conv); // 无压缩 → meta 写 boundary=0/summary=null

    var conv2 = Conversation.init(a);
    defer conv2.deinit();
    try loadTranscript(&conv2, writer.dir, a);
    try std.testing.expectEqual(@as(usize, 2), conv2.len());
    try std.testing.expectEqual(@as(usize, 0), conv2.compact_boundary);
    try std.testing.expect(conv2.compact_summary == null);
    try std.testing.expectEqual(@as(usize, 2), conv2.activeMessages().len); // 无投影=全量活跃
}

test "write tool_use and tool_result roundtrip" {
    const a = std.testing.allocator;
    const tmp_home = blk_home: {
        var _tb: [512]u8 = undefined;
        break :blk_home try std.fmt.allocPrint(a, "{s}/cc-zig-transcript-test-tu-{d}", .{ @import("metacodes-base").tools.test_tmp.dir(&_tb), util_time.nowMs() });
    };
    defer {
        util_fs.testing.rmrfBestEffort(tmp_home);
        a.free(tmp_home);
    }

    var writer = try Writer.init(a, "/dummy", .{ .path = tmp_home }, "claude-sonnet", genSessionId());
    defer writer.deinit();

    var conv = Conversation.init(a);
    defer conv.deinit();

    const blks = try a.alloc(msg_mod.Block, 1);
    blks[0] = .{ .tool_use = .{
        .id = try a.dupe(u8, "t1"),
        .name = try a.dupe(u8, "Read"),
        .input = try a.dupe(u8, "{\"path\":\"/x\"}"),
    } };
    try conv.append(.{ .role = .assistant, .blocks = blks });

    const blks2 = try a.alloc(msg_mod.Block, 1);
    blks2[0] = .{ .tool_result = .{
        .tool_use_id = try a.dupe(u8, "t1"),
        .content = try a.dupe(u8, "file content here"),
        .is_error = false,
    } };
    try conv.append(.{ .role = .user, .blocks = blks2 });

    writer.flush(&conv);

    var conv2 = Conversation.init(a);
    defer conv2.deinit();
    try loadTranscript(&conv2, writer.dir, a);
    try std.testing.expect(conv2.len() == 2);
    try std.testing.expect(@as(std.meta.Tag(msg_mod.Block), conv2.messages.items[0].blocks[0]) == .tool_use);
    try std.testing.expect(@as(std.meta.Tag(msg_mod.Block), conv2.messages.items[1].blocks[0]) == .tool_result);
    try std.testing.expectEqualStrings("file content here", conv2.messages.items[1].blocks[0].tool_result.content);
}

test "listSessions orders by last_modified desc" {
    const a = std.testing.allocator;
    // 可移植临时目录(POSIX /tmp / Windows TEMP,正斜杠)。
    var _tb: [512]u8 = undefined;
    const tmp_home = try std.fmt.allocPrint(a, "{s}/cc-zig-transcript-list-test-{d}", .{ @import("metacodes-base").tools.test_tmp.dir(&_tb), util_time.nowMs() });
    defer {
        util_fs.testing.rmrfBestEffort(tmp_home);
        a.free(tmp_home);
    }

    // 写三个 session
    var i: usize = 0;
    while (i < 3) : (i += 1) {
        var w = try Writer.init(a, "/project-X", .{ .path = tmp_home }, "m", genSessionId());
        defer w.deinit();
        var conv = Conversation.init(a);
        defer conv.deinit();
        const fmt_buf = try std.fmt.allocPrint(a, "msg {d}", .{i});
        defer a.free(fmt_buf);
        try conv.appendText(.user, fmt_buf);
        w.flush(&conv);
        // 保证时间戳不同(Zig 0.16 无 std.time.sleep,用 std.c.nanosleep)。
        util_time.sleepMs(2);
    }

    const list = try listSessions("/project-X", .{ .path = tmp_home }, a);
    defer freeSessionList(list, a);

    try std.testing.expect(list.len == 3);
    // 降序：最新的在前
    try std.testing.expect(list[0].last_modified_ns >= list[1].last_modified_ns);
    try std.testing.expect(list[1].last_modified_ns >= list[2].last_modified_ns);
}

test "image + thinking 块 transcript roundtrip(issue #10 会话恢复语义)" {
    // image:媒体类型/base64 原样恢复。thinking:写侧一直会写,读侧此前缺分支 →
    // 任何带 thinking 的会话 resume 整体失败(随 image 支持一并修复,此测试锁定)。
    const a = std.testing.allocator;
    const tmp_home = blk_home: {
        var _tb: [512]u8 = undefined;
        break :blk_home try std.fmt.allocPrint(a, "{s}/cc-zig-transcript-test-img-{d}", .{ @import("metacodes-base").tools.test_tmp.dir(&_tb), util_time.nowMs() });
    };
    defer {
        util_fs.testing.rmrfBestEffort(tmp_home);
        a.free(tmp_home);
    }

    var writer = try Writer.init(a, "/dummy", .{ .path = tmp_home }, "claude-sonnet", genSessionId());
    defer writer.deinit();

    var conv = Conversation.init(a);
    defer conv.deinit();

    const blks = try a.alloc(msg_mod.Block, 3);
    blks[0] = .{ .text = try a.dupe(u8, "这是截图") };
    blks[1] = .{ .image = .{
        .media_type = try a.dupe(u8, "image/png"),
        .data = try a.dupe(u8, "UE5HREFUQQ=="),
    } };
    blks[2] = .{ .image = .{
        .media_type = try a.dupe(u8, "image/jpeg"),
        .data = try a.dupe(u8, "SlBFRw=="),
    } };
    try conv.append(.{ .role = .user, .blocks = blks });

    const blks2 = try a.alloc(msg_mod.Block, 2);
    blks2[0] = .{ .thinking = try a.dupe(u8, "推理内容") };
    blks2[1] = .{ .text = try a.dupe(u8, "两张图分别是…") };
    try conv.append(.{ .role = .assistant, .blocks = blks2 });

    writer.flush(&conv);

    var conv2 = Conversation.init(a);
    defer conv2.deinit();
    try loadTranscript(&conv2, writer.dir, a);
    try std.testing.expectEqual(@as(usize, 2), conv2.len());
    const user_blocks = conv2.messages.items[0].blocks;
    try std.testing.expectEqual(@as(usize, 3), user_blocks.len);
    try std.testing.expectEqualStrings("这是截图", user_blocks[0].text);
    try std.testing.expectEqualStrings("image/png", user_blocks[1].image.media_type);
    try std.testing.expectEqualStrings("UE5HREFUQQ==", user_blocks[1].image.data);
    try std.testing.expectEqualStrings("image/jpeg", user_blocks[2].image.media_type);
    const asst_blocks = conv2.messages.items[1].blocks;
    try std.testing.expectEqualStrings("推理内容", asst_blocks[0].thinking);
    try std.testing.expectEqualStrings("两张图分别是…", asst_blocks[1].text);
}

test "a session with four 3,750,000-byte images and a Read image result reopens past the 16 MiB line and 4 MiB string bounds" {
    const a = std.testing.allocator;
    const max_image_bytes = types.MAX_IMAGE_BYTES;
    const base64_len = std.base64.standard.Encoder.calcSize(max_image_bytes);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);

    var writer = try Writer.init(a, "/dummy", .{ .path = root_buf[0..root_len] }, "m", genSessionId());
    defer writer.deinit();
    var conv = Conversation.init(a);
    defer conv.deinit();

    const user_blocks = try a.alloc(msg_mod.Block, 5);
    user_blocks[0] = .{ .text = try a.dupe(u8, "look") };
    for (user_blocks[1..], 0..) |*block, i| {
        const data = try a.alloc(u8, base64_len);
        @memset(data, "ABCD"[i]);
        block.* = .{ .image = .{ .media_type = try a.dupe(u8, "image/png"), .data = data } };
    }
    try conv.append(.{ .role = .user, .blocks = user_blocks });

    const call_blocks = try a.alloc(msg_mod.Block, 1);
    call_blocks[0] = .{ .tool_use = .{ .id = try a.dupe(u8, "t1"), .name = try a.dupe(u8, "Read"), .input = try a.dupe(u8, "{\"path\":\"shot.png\"}") } };
    try conv.append(.{ .role = .assistant, .blocks = call_blocks });

    const result_prefix = "{\"type\":\"image\",\"media_type\":\"image/png\",\"data\":\"";
    const result_content = try a.alloc(u8, result_prefix.len + base64_len + 2);
    @memcpy(result_content[0..result_prefix.len], result_prefix);
    @memset(result_content[result_prefix.len..][0..base64_len], 'E');
    @memcpy(result_content[result_prefix.len + base64_len ..], "\"}");
    const result_blocks = try a.alloc(msg_mod.Block, 1);
    result_blocks[0] = .{ .tool_result = .{ .tool_use_id = try a.dupe(u8, "t1"), .content = result_content, .is_error = false } };
    try conv.append(.{ .role = .user, .blocks = result_blocks });

    writer.flush(&conv);

    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fmt.bufPrint(&root_buf, "{s}/transcript.jsonl", .{writer.dir}), a, .limited(MAX_TRANSCRIPT_BYTES));
    defer a.free(bytes);
    const first_line = bytes[0..std.mem.indexOfScalar(u8, bytes, '\n').?];
    try std.testing.expect(first_line.len > 16 * 1024 * 1024);
    try std.testing.expect(result_content.len > 4 * 1024 * 1024);

    try ensureLoadable(a, conv.messages.items);

    var resumed = Conversation.init(a);
    defer resumed.deinit();
    try loadTranscriptForResume(&resumed, writer.dir, a, &writer.session_lock);
    try std.testing.expectEqual(@as(usize, 3), resumed.len());
    const images = resumed.messages.items[0].blocks;
    try std.testing.expectEqual(@as(usize, 5), images.len);
    for (images[1..], user_blocks[1..]) |got, want| try std.testing.expectEqualStrings(want.image.data, got.image.data);
    try std.testing.expectEqualStrings(result_content, resumed.messages.items[2].blocks[0].tool_result.content);

    const prepared = try prepareTranscriptImport(bytes, a);
    defer if (prepared.repaired_bytes) |b| a.free(b);
    try std.testing.expectEqual(@as(usize, 3), prepared.message_count);
    try std.testing.expect(prepared.repaired_bytes == null);
}

test "a session an earlier version saved with a tool result of 5 MiB or 20 MiB once escaped reads back through resume, inspect, import and list" {
    const a = std.testing.allocator;
    for ([_]usize{ 5 * 1024 * 1024, 20 * 1024 * 1024 }) |escaped_len| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root: StateRoot = .{ .path = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)] };
        const dir = try sessionDir(a, root, "/dummy/cwd", genSessionId());
        defer a.free(dir);
        try util_fs.mkdirParents(dir);

        const content = try a.alloc(u8, escaped_len / 2);
        defer a.free(content);
        for (content, 0..) |*c, i| c.* = if (i % 2 == 0) '"' else '\\';
        var call_blocks = [_]msg_mod.Block{.{ .tool_use = .{ .id = @constCast("t1"), .name = @constCast("Bash"), .input = @constCast("{\"command\":\"cat out\"}") } }};
        var result_blocks = [_]msg_mod.Block{.{ .tool_result = .{ .tool_use_id = @constCast("t1"), .content = content, .is_error = false } }};
        const messages = [_]msg_mod.Message{
            .{ .role = .assistant, .blocks = &call_blocks },
            .{ .role = .user, .blocks = &result_blocks },
        };
        var rendered: std.Io.Writer.Allocating = .init(a);
        defer rendered.deinit();
        for (&messages) |*m| {
            try Writer.renderMessageJson(&rendered.writer, m);
            try rendered.writer.writeByte('\n');
        }
        try std.testing.expect(rendered.written().len > escaped_len);
        try writeTestFile(a, dir, "meta.json", "{\"format_version\":1,\"writer_product\":\"metacodes\",\"kernel_version\":\"0.18.2\",\"model\":\"m\",\"last_modified_ns\":1,\"message_count\":2,\"title_guess\":\"cat out\",\"compact_boundary\":0,\"compact_summary\":null}\n");
        try writeTestFile(a, dir, "transcript.jsonl", rendered.written());

        {
            var held = try session_lock.SessionLock.acquire(dir);
            defer held.release();
            var resumed = Conversation.init(a);
            defer resumed.deinit();
            try loadTranscriptForResume(&resumed, dir, a, &held);
            try std.testing.expectEqualStrings(content, resumed.messages.items[1].blocks[0].tool_result.content);
        }
        {
            var claim = try Claim.acquire(a, dir);
            defer claim.release();
            var inspected = try claim.inspect(a);
            defer inspected.deinit(a);
            try std.testing.expect(inspected.present.complete);
            try std.testing.expectEqualStrings(content, inspected.present.conversation.messages.items[1].blocks[0].tool_result.content);
        }
        const prepared = try prepareTranscriptImport(rendered.written(), a);
        defer if (prepared.repaired_bytes) |b| a.free(b);
        try std.testing.expectEqual(@as(usize, 2), prepared.message_count);
        try ensureLoadable(a, &messages);

        const list = try listSessions("/dummy/cwd", root, a);
        defer freeSessionList(list, a);
        try std.testing.expectEqual(@as(usize, 1), list.len);

        const after = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fmt.bufPrint(&root_buf, "{s}/transcript.jsonl", .{dir}), a, .limited(MAX_TRANSCRIPT_BYTES));
        defer a.free(after);
        try std.testing.expectEqualStrings(rendered.written(), after);
    }
}

test "a transcript line just under the 128 MiB file bound loads" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const dir = try sessionDir(a, .{ .path = root_buf[0..root_len] }, "/dummy/cwd", genSessionId());
    defer a.free(dir);
    try util_fs.mkdirParents(dir);

    const prefix = "{\"role\":\"user\",\"blocks\":[{\"type\":\"tool_result\",\"tool_use_id\":\"t1\",\"content\":\"";
    const suffix = "\",\"is_error\":false}]}\n";
    const line = try a.alloc(u8, MAX_TRANSCRIPT_BYTES);
    defer a.free(line);
    @memcpy(line[0..prefix.len], prefix);
    const payload = line[prefix.len .. line.len - suffix.len];
    var i: usize = 0;
    while (i + 1 < payload.len) : (i += 2) @memcpy(payload[i..][0..2], "\\\"");
    if (i < payload.len) payload[i] = 'x';
    @memcpy(line[line.len - suffix.len ..], suffix);
    try writeTestFile(a, dir, "transcript.jsonl", line);

    var conv = Conversation.init(a);
    defer conv.deinit();
    try loadTranscript(&conv, dir, a);
    try std.testing.expectEqual(@as(usize, 1), conv.len());
    try std.testing.expectEqual(payload.len / 2 + payload.len % 2, conv.messages.items[0].blocks[0].tool_result.content.len);
}

test "reasoning_item 块 transcript roundtrip(issue #23 跨 resume 的推理续传)" {
    // `store:false` 下推理状态只存在于客户端:resume 后必须逐字节还原,
    // 否则续传的会话就把 encrypted_content 永久丢了。
    const a = std.testing.allocator;
    const tmp_home = blk_home: {
        var _tb: [512]u8 = undefined;
        break :blk_home try std.fmt.allocPrint(a, "{s}/cc-zig-transcript-test-reason-{d}", .{ @import("metacodes-base").tools.test_tmp.dir(&_tb), util_time.nowMs() });
    };
    defer {
        util_fs.testing.rmrfBestEffort(tmp_home);
        a.free(tmp_home);
    }

    var writer = try Writer.init(a, "/dummy", .{ .path = tmp_home }, "gpt-5.2", genSessionId());
    defer writer.deinit();

    var conv = Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "what time is it");

    const item_json =
        "{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[],\"encrypted_content\":\"opaque\\\"quoted\"}";
    const blks = try a.alloc(msg_mod.Block, 2);
    blks[0] = .{ .reasoning_item = .{
        .model = try a.dupe(u8, "gpt-5.2"),
        .json = try a.dupe(u8, item_json),
    } };
    blks[1] = .{ .tool_use = .{
        .id = try a.dupe(u8, "call_1"),
        .name = try a.dupe(u8, "get_time"),
        .input = try a.dupe(u8, "{}"),
    } };
    try conv.append(.{ .role = .assistant, .blocks = blks });

    writer.flush(&conv);

    var conv2 = Conversation.init(a);
    defer conv2.deinit();
    try loadTranscript(&conv2, writer.dir, a);
    try std.testing.expectEqual(@as(usize, 2), conv2.len());
    const asst = conv2.messages.items[1].blocks;
    try std.testing.expectEqual(@as(usize, 2), asst.len);
    try std.testing.expectEqualStrings("gpt-5.2", asst[0].reasoning_item.model);
    try std.testing.expectEqualStrings(item_json, asst[0].reasoning_item.json);
    try std.testing.expectEqualStrings("call_1", asst[1].tool_use.id);
}

test "title_guess: 纯图首条不锁死标题,后续 user text 胜出;全程无 text 才落 [image]" {
    const a = std.testing.allocator;
    const tmp_home = blk_home: {
        var _tb: [512]u8 = undefined;
        break :blk_home try std.fmt.allocPrint(a, "{s}/cc-zig-transcript-title-img-{d}", .{ @import("metacodes-base").tools.test_tmp.dir(&_tb), util_time.nowMs() });
    };
    defer {
        util_fs.testing.rmrfBestEffort(tmp_home);
        a.free(tmp_home);
    }
    var writer = try Writer.init(a, "/dummy", .{ .path = tmp_home }, "m", genSessionId());
    defer writer.deinit();

    var conv = Conversation.init(a);
    defer conv.deinit();
    const blks = try a.alloc(msg_mod.Block, 1);
    blks[0] = .{ .image = .{ .media_type = try a.dupe(u8, "image/png"), .data = try a.dupe(u8, "UE5H") } };
    try conv.append(.{ .role = .user, .blocks = blks });
    writer.flush(&conv);

    {
        const raw = try readMetaForTest(a, writer.dir);
        defer a.free(raw);
        try std.testing.expect(std.mem.indexOf(u8, raw, "\"title_guess\":\"[image]\"") != null);
    }

    // 后续 user text → 标题被 text 取代(不被 [image] 占位锁死)。
    try conv.appendText(.user, "fix the login bug");
    writer.flush(&conv);
    {
        const raw = try readMetaForTest(a, writer.dir);
        defer a.free(raw);
        try std.testing.expect(std.mem.indexOf(u8, raw, "\"title_guess\":\"fix the login bug\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, raw, "[image]") == null);
    }
}

test "title_guess: 跳过宿主上下文、host 消息和门控注入,用户在别处打的标签照常做标题" {
    const a = std.testing.allocator;
    const context = (try context_blocks.render(a, &.{.{ .label = "currentDate", .text = "Today's date is 2026/12/19." }})).?;
    defer a.free(context);
    var conv = Conversation.init(a);
    defer conv.deinit();
    try conv.appendUserParts(&.{.{ .text = context }});
    try conv.appendHostText("a note the host added");
    try conv.appendText(.user, "[progress update]\nsay where you are");
    try std.testing.expectEqualStrings("", titleGuess(conv.messages.items));
    try conv.appendUserParts(&.{ .{ .text = context }, .{ .text = "<system-reminder> is a tag I saw" } });
    try conv.appendText(.user, "later");
    try std.testing.expectEqualStrings("<system-reminder> is a tag I saw", titleGuess(conv.messages.items));

    var typed = Conversation.init(a);
    defer typed.deinit();
    const forged = try std.mem.concat(a, u8, &.{ "see: ", context });
    defer a.free(forged);
    try typed.appendText(.user, forged);
    try std.testing.expectEqualStrings(utf8.pagePrefix(forged, 80), titleGuess(typed.messages.items));
}

test "title_guess: Skill 调用记作用户打的 /名字 参数,清掉控制字符并截到 80 字节" {
    const a = std.testing.allocator;
    const lead = "{\"type\":\"metask.skill-invocation/v1\",\"catalog_revision\":\"" ++ "a" ** 64 ++ "\",\"skill_id\":\"" ++ "b" ** 64 ++ "\",\"invocation_name\":\"notes\",\"arguments\":{\"values\":[";
    const cases = [_]struct { []const u8, []const u8 }{
        .{ lead ++ "]}}", "/notes" },
        .{ lead ++ "\"v1.2\",\"two words\",\"\",\"it's\",\"a\\\\b\",\"line\\nbreak\"]}}", "/notes v1.2 \"two words\" \"\" \"it's\" \"a\\\\b\" \"line\\nbreak\"" },
        .{ lead ++ "\"red\\u001b[31m\",\"del\\u007f\",\"c1\\u0085\",\"crlf\\r\"]}}", "/notes red\u{FFFD}[31m del\u{FFFD} c1\u{FFFD} crlf\u{FFFD}" },
        .{ lead ++ "\"" ++ "é" ** 60 ++ "\"]}}", "/notes " ++ "é" ** 36 },
        .{ lead ++ "\"x\"]}", lead ++ "\"x\"]}" },
    };
    for (cases) |case| {
        var conv = Conversation.init(a);
        defer conv.deinit();
        try conv.appendText(.user, case[0]);
        try conv.appendText(.user, "# Skill: notes\n\nWrite the notes.");
        var buf: TitleBuffer = undefined;
        const title = displayTitle(titleGuess(conv.messages.items), &buf);
        try std.testing.expectEqualStrings(utf8.pagePrefix(case[1], 80), title);
        try std.testing.expect(title.len <= 80);
    }
}

fn readFileForTest(allocator: std.mem.Allocator, session_dir: []const u8, name: []const u8) ![]u8 {
    var pbuf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try std.fmt.bufPrint(&pbuf, "{s}/{s}\x00", .{ session_dir, name });
    const fd = pfs.open(@ptrCast(path.ptr), .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
    if (fd < 0) return error.OpenFailed;
    defer _ = pfs.close(fd);
    var all = std.ArrayList(u8).empty;
    errdefer all.deinit(allocator);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = pfs.read(fd, &buf);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        try all.appendSlice(allocator, buf[0..@intCast(n)]);
    }
    return all.toOwnedSlice(allocator);
}

fn readMetaForTest(allocator: std.mem.Allocator, session_dir: []const u8) ![]u8 {
    return readFileForTest(allocator, session_dir, "meta.json");
}

test "旧的含 PDF 会话:明确拒绝,且绝不半读(撤回兼容策略)" {
    const a = std.testing.allocator;
    const tmp_home = blk_home: {
        var _tb: [512]u8 = undefined;
        break :blk_home try std.fmt.allocPrint(a, "{s}/cc-zig-transcript-withdrawn-{d}", .{ @import("metacodes-base").tools.test_tmp.dir(&_tb), util_time.nowMs() });
    };
    defer {
        util_fs.testing.rmrfBestEffort(tmp_home);
        a.free(tmp_home);
    }
    var writer = try Writer.init(a, "/dummy", .{ .path = tmp_home }, "claude-sonnet-4", genSessionId());
    defer writer.deinit();

    // 手写一份 revision-16 时代写下的 transcript:两条正常消息 + 一条 document 块。
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/transcript.jsonl\x00", .{writer.dir});
    const fd = pfs.open(@ptrCast(path.ptr), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return error.SkipZigTest;
    const legacy =
        "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"first\"}]}\n" ++
        "{\"role\":\"assistant\",\"blocks\":[{\"type\":\"text\",\"text\":\"second\"}]}\n" ++
        "{\"role\":\"user\",\"blocks\":[{\"type\":\"document\",\"media_type\":\"application/pdf\"," ++
        "\"title\":\"r.pdf\",\"pages\":2,\"data\":\"JVBERi0xLjcK\"}]}\n";
    _ = pfs.write(fd, legacy);
    pfs.close(fd);

    var conv = Conversation.init(a);
    defer conv.deinit();
    // ① 明确、专属的错误 —— 不是通用 InvalidTranscript,上层据此给可行动提示。
    try std.testing.expectError(error.WithdrawnDocumentBlock, loadTranscript(&conv, writer.dir, a));
    // ② 绝不半读:失败前那两条已解析成功的消息一条都不许进 conversation。
    try std.testing.expectEqual(@as(usize, 0), conv.len());
}

test "回退边界:thinking round-trip 与 [image] 标题兜底必须完好" {
    const a = std.testing.allocator;
    const tmp_home = blk_home: {
        var _tb: [512]u8 = undefined;
        break :blk_home try std.fmt.allocPrint(a, "{s}/cc-zig-transcript-boundary-{d}", .{ @import("metacodes-base").tools.test_tmp.dir(&_tb), util_time.nowMs() });
    };
    defer {
        util_fs.testing.rmrfBestEffort(tmp_home);
        a.free(tmp_home);
    }
    var writer = try Writer.init(a, "/dummy", .{ .path = tmp_home }, "claude-sonnet-4", genSessionId());
    defer writer.deinit();

    var conv = Conversation.init(a);
    defer conv.deinit();
    // 纯图会话(无任何 user text):标题兜底必须仍是 [image]。
    const user_blocks = try a.alloc(msg_mod.Block, 1);
    user_blocks[0] = .{ .image = .{
        .media_type = try a.dupe(u8, "image/png"),
        .data = try a.dupe(u8, "UE5HREFUQQ=="),
    } };
    try conv.append(.{ .role = .user, .blocks = user_blocks });
    // thinking 块必须写得出、也读得回(#10 时代修好的 round-trip)。
    const asst_blocks = try a.alloc(msg_mod.Block, 2);
    asst_blocks[0] = .{ .thinking = try a.dupe(u8, "推理内容") };
    asst_blocks[1] = .{ .text = try a.dupe(u8, "答案") };
    try conv.append(.{ .role = .assistant, .blocks = asst_blocks });
    writer.flush(&conv);

    var restored = Conversation.init(a);
    defer restored.deinit();
    try loadTranscript(&restored, writer.dir, a);
    try std.testing.expectEqual(@as(usize, 2), restored.len());
    try std.testing.expectEqualStrings("image/png", restored.messages.items[0].blocks[0].image.media_type);
    try std.testing.expectEqualStrings("推理内容", restored.messages.items[1].blocks[0].thinking);
    try std.testing.expectEqualStrings("答案", restored.messages.items[1].blocks[1].text);

    var meta_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const meta_path = try std.fmt.bufPrint(&meta_buf, "{s}/meta.json\x00", .{writer.dir});
    const meta_fd = pfs.open(@ptrCast(meta_path.ptr), .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
    if (meta_fd < 0) return error.SkipZigTest;
    defer _ = pfs.close(meta_fd);
    var meta: [1024]u8 = undefined;
    const n = pfs.read(meta_fd, &meta);
    try std.testing.expect(n > 0);
    try std.testing.expect(std.mem.indexOf(u8, meta[0..@intCast(n)], "[image]") != null);
}

const LoadOutcome = union(enum) {
    /// loadTranscript 报错;载荷 = 失败后 conversation 里剩下的消息数(必须为 0)。
    failed: usize,
    /// loadTranscript 成功(注入的失败可能被非致命的 meta 路径吸收)。
    loaded: struct { len: usize, boundary: usize, has_summary: bool },
};

fn loadIntoFreshConversation(a: std.mem.Allocator, dir: []const u8) !LoadOutcome {
    var conv = Conversation.init(a);
    defer conv.deinit();
    loadTranscript(&conv, dir, a) catch |e| {
        try std.testing.expectEqual(error.OutOfMemory, e);
        return .{ .failed = conv.len() };
    };
    return .{ .loaded = .{
        .len = conv.len(),
        .boundary = conv.compact_boundary,
        .has_summary = conv.compact_summary != null,
    } };
}

test "原子提交:任意分配点失败都不留半填充、不二次释放(FailingAllocator 逐点扫描;PR #46 review A)" {
    const base = std.testing.allocator;
    const tmp_home = blk_home: {
        var _tb: [512]u8 = undefined;
        break :blk_home try std.fmt.allocPrint(base, "{s}/cc-zig-transcript-oomsweep-{d}", .{ @import("metacodes-base").tools.test_tmp.dir(&_tb), util_time.nowMs() });
    };
    defer {
        util_fs.testing.rmrfBestEffort(tmp_home);
        base.free(tmp_home);
    }
    var writer = try Writer.init(base, "/dummy", .{ .path = tmp_home }, "claude-sonnet-4", genSessionId());
    defer writer.deinit();
    {
        var conv = Conversation.init(base);
        defer conv.deinit();
        // 48 条:让 messages 列表在转移期间跨过 5/12/23/39 四个扩容点——旧实现正是
        // 在第 k>0 次扩容失败时把已转移的前缀二次释放(4 条消息时初始容量已够,
        // 扫不到)。扫描代价随消息数平方增长(每个分配点都重跑一次加载),128 条在
        // Debug 下要 20 秒以上,会挤压同机并行的时序敏感 L2;48 条约 3 秒,覆盖不变。
        var i: usize = 0;
        while (i < 48) : (i += 1) {
            try conv.appendText(if (i % 2 == 0) .user else .assistant, "message body");
        }
        // 带一份持久化的压缩投影:meta 路径的失败被 loadTranscript 当非致命吞掉,
        // 所以它只允许"整体没恢复"(0/null),不允许半恢复(boundary 推进、summary
        // 为空)——那会让模型悄悄丢掉前缀(review F1)。
        conv.compact_boundary = 1;
        conv.compact_summary = try base.dupe(u8, "SUMMARY");
        writer.flush(&conv);
    }

    var idx: usize = 0;
    while (idx < 100_000) : (idx += 1) {
        var fa = std.testing.FailingAllocator.init(base, .{ .fail_index = idx });
        const outcome = try loadIntoFreshConversation(fa.allocator(), writer.dir);
        if (!fa.has_induced_failure) break; // 这一轮没注入失败 = 扫描完毕
        switch (outcome) {
            // 报错的一轮:conversation 一条都不许留。半填充是唯一不允许的结果。
            .failed => |left| try std.testing.expectEqual(@as(usize, 0), left),
            // 成功的一轮:消息齐全,投影要么完整恢复、要么完全未恢复。
            .loaded => |l| {
                try std.testing.expectEqual(@as(usize, 48), l.len);
                try std.testing.expect((l.boundary == 1 and l.has_summary) or
                    (l.boundary == 0 and !l.has_summary));
            },
        }
    }
    try std.testing.expect(idx < 100_000); // 扫描必须自然收敛
}

test "transcript.jsonl 读失败(EISDIR)→ 明确 ReadFailed,不当 EOF 静默恢复空会话(PR #46 review B)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const tmp_home = blk_home: {
        var _tb: [512]u8 = undefined;
        break :blk_home try std.fmt.allocPrint(a, "{s}/cc-zig-transcript-readfail-{d}", .{ @import("metacodes-base").tools.test_tmp.dir(&_tb), util_time.nowMs() });
    };
    defer {
        util_fs.testing.rmrfBestEffort(tmp_home);
        a.free(tmp_home);
    }
    // 把 transcript.jsonl 做成目录:open(O_RDONLY) 成功,read 返回 -1(EISDIR)。
    // 旧实现把 -1 当 EOF → 零行 → "成功"恢复出一个空会话。
    const session_dir = try std.fmt.allocPrint(a, "{s}/sess", .{tmp_home});
    defer a.free(session_dir);
    const bogus = try std.fmt.allocPrint(a, "{s}/transcript.jsonl", .{session_dir});
    defer a.free(bogus);
    try util_fs.mkdirParents(bogus);

    var conv = Conversation.init(a);
    defer conv.deinit();
    try std.testing.expectError(error.ReadFailed, loadTranscript(&conv, session_dir, a));
    try std.testing.expectEqual(@as(usize, 0), conv.len());
}

test "oversized meta.json fails closed across writable paths with zero disk mutations and read-only skips lock" {
    const a = std.testing.allocator;
    const tmp_home = blk_home: {
        var _tb: [512]u8 = undefined;
        break :blk_home try std.fmt.allocPrint(a, "{s}/cc-zig-transcript-oversized-meta-{d}", .{ @import("metacodes-base").tools.test_tmp.dir(&_tb), util_time.nowMs() });
    };
    defer {
        util_fs.testing.rmrfBestEffort(tmp_home);
        a.free(tmp_home);
    }
    const sid = genSessionId();
    const dir = try sessionDir(a, .{ .path = tmp_home }, "/dummy", sid);
    defer a.free(dir);
    try util_fs.mkdirParents(dir);

    const pad = try a.alloc(u8, MAX_META_BYTES + 128);
    defer a.free(pad);
    @memset(pad, 'x');
    const oversized_meta = try std.fmt.allocPrint(a, "{{\"format_version\":2,\"writer_product\":\"future-cli\",\"pad\":\"{s}\"}}\n", .{pad});
    defer a.free(oversized_meta);
    const transcript_body = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"hello\"}]}\n";

    {
        const mpath = try std.fmt.allocPrint(a, "{s}/meta.json\x00", .{dir});
        defer a.free(mpath);
        const fd = pfs.open(@ptrCast(mpath.ptr), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
        if (fd < 0) return error.OpenFailed;
        defer _ = pfs.close(fd);
        var off: usize = 0;
        while (off < oversized_meta.len) {
            const n = pfs.write(fd, oversized_meta[off..]);
            if (n <= 0) return error.WriteFailed;
            off += @intCast(n);
        }
    }
    {
        const tpath = try std.fmt.allocPrint(a, "{s}/transcript.jsonl\x00", .{dir});
        defer a.free(tpath);
        const fd = pfs.open(@ptrCast(tpath.ptr), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
        if (fd < 0) return error.OpenFailed;
        defer _ = pfs.close(fd);
        _ = pfs.write(fd, transcript_body);
    }

    try std.testing.expectError(error.MetaTooLarge, checkWritableFormat(dir, a));
    try std.testing.expectError(error.MetaTooLarge, Writer.init(a, "/dummy", .{ .path = tmp_home }, "m", sid));

    {
        var conv = Conversation.init(a);
        defer conv.deinit();
        try loadTranscript(&conv, dir, a);
        try std.testing.expectEqual(@as(usize, 1), conv.len());
    }

    const lock_path = try std.fmt.allocPrint(a, "{s}/session.lock\x00", .{dir});
    defer a.free(lock_path);
    try std.testing.expect(!pfs.exists(@ptrCast(lock_path.ptr)));
    const tlock_path = try std.fmt.allocPrint(a, "{s}/transcript.jsonl.lock\x00", .{dir});
    defer a.free(tlock_path);
    try std.testing.expect(!pfs.exists(@ptrCast(tlock_path.ptr)));

    {
        var lock = try session_lock.SessionLock.acquire(dir);
        defer lock.release();
        var conv = Conversation.init(a);
        defer conv.deinit();
        try std.testing.expectError(error.MetaTooLarge, loadTranscriptForResume(&conv, dir, a, &lock));
        try std.testing.expectEqual(@as(usize, 0), conv.len());
    }
    try std.testing.expectError(error.MetaTooLarge, Claim.acquire(a, dir));
    try std.testing.expect(!pfs.exists(@ptrCast(tlock_path.ptr)));

    const meta_after = try readMetaForTest(a, dir);
    defer a.free(meta_after);
    try std.testing.expectEqualStrings(oversized_meta, meta_after);
}

test "malformed and corrupted v2 meta.json fail closed before lock across all writable entry points" {
    const a = std.testing.allocator;
    const tmp_home = blk_home: {
        var _tb: [512]u8 = undefined;
        break :blk_home try std.fmt.allocPrint(a, "{s}/cc-zig-transcript-corrupt-meta-{d}", .{ @import("metacodes-base").tools.test_tmp.dir(&_tb), util_time.nowMs() });
    };
    defer {
        util_fs.testing.rmrfBestEffort(tmp_home);
        a.free(tmp_home);
    }
    const transcript_body = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"hello\"}]}\n";

    const Case = struct {
        meta: []const u8,
        writable_err: anyerror,
        restorable_err: ?anyerror,
    };
    const cases = [_]Case{
        .{ .meta = "{\"format_version\":0,\"model\":\"m\"}\n", .writable_err = error.InvalidMeta, .restorable_err = error.InvalidMeta },
        .{ .meta = "{\"format_version\":2,\"writer_product\":\"future-cli\",\"broken", .writable_err = error.UnsupportedTranscriptFormat, .restorable_err = error.UnsupportedTranscriptFormat },
        .{ .meta = "{\"model\":\"m\",\"format_version\":2", .writable_err = error.UnsupportedTranscriptFormat, .restorable_err = error.UnsupportedTranscriptFormat },
        .{ .meta = "{\"model\":oops}\n", .writable_err = error.InvalidMeta, .restorable_err = error.InvalidMeta },
        .{ .meta = "{\"model\":\"m\",\"format_vers", .writable_err = error.InvalidMeta, .restorable_err = error.InvalidMeta },
        .{ .meta = "{\"model\":\"m\",\"title_gu", .writable_err = error.InvalidMeta, .restorable_err = error.InvalidMeta },
        .{ .meta = "{\"model\":\"m\",", .writable_err = error.InvalidMeta, .restorable_err = error.InvalidMeta },
        .{ .meta = "{\"format_version\":1", .writable_err = error.InvalidMeta, .restorable_err = error.InvalidMeta },
        .{ .meta = "{\"format_version\":1,\"format_vers", .writable_err = error.InvalidMeta, .restorable_err = error.InvalidMeta },
        .{ .meta = "{\"format_version\":1,\"model\":\"m\",\"title_gu", .writable_err = error.InvalidMeta, .restorable_err = null },
    };

    for (cases) |c| {
        const sid = genSessionId();
        const dir = try sessionDir(a, .{ .path = tmp_home }, "/dummy", sid);
        defer a.free(dir);
        try util_fs.mkdirParents(dir);
        try writeTestFile(a, dir, "meta.json", c.meta);
        try writeTestFile(a, dir, "transcript.jsonl", transcript_body);

        try std.testing.expectError(c.writable_err, checkWritableFormat(dir, a));
        try std.testing.expectError(c.writable_err, Writer.init(a, "/dummy", .{ .path = tmp_home }, "m", sid));
        const open_dir = try a.dupe(u8, dir);
        errdefer a.free(open_dir);
        try std.testing.expectError(c.writable_err, Writer.openExisting(a, open_dir, "m", 1));
        a.free(open_dir);

        if (c.restorable_err) |rerr| {
            try std.testing.expectError(rerr, checkRestorableFormat(dir, a));
            try std.testing.expectError(rerr, Claim.acquire(a, dir));
        } else {
            try checkRestorableFormat(dir, a);
        }

        {
            var conv = Conversation.init(a);
            defer conv.deinit();
            try loadTranscript(&conv, dir, a);
            try std.testing.expectEqual(@as(usize, 1), conv.len());
        }

        const lock_path = try std.fmt.allocPrint(a, "{s}/session.lock\x00", .{dir});
        defer a.free(lock_path);
        try std.testing.expect(!pfs.exists(@ptrCast(lock_path.ptr)));
        const tlock_path = try std.fmt.allocPrint(a, "{s}/transcript.jsonl.lock\x00", .{dir});
        defer a.free(tlock_path);
        try std.testing.expect(!pfs.exists(@ptrCast(tlock_path.ptr)));

        {
            var lock = try session_lock.SessionLock.acquire(dir);
            defer lock.release();
            var conv = Conversation.init(a);
            defer conv.deinit();
            try std.testing.expectError(c.writable_err, loadTranscriptForResume(&conv, dir, a, &lock));
            try std.testing.expectEqual(@as(usize, 0), conv.len());
        }

        const meta_after = try readMetaForTest(a, dir);
        defer a.free(meta_after);
        try std.testing.expectEqualStrings(c.meta, meta_after);
    }

    const absent_sid = genSessionId();
    const absent_dir = try sessionDir(a, .{ .path = tmp_home }, "/dummy", absent_sid);
    defer a.free(absent_dir);
    try util_fs.mkdirParents(absent_dir);
    try checkWritableFormat(absent_dir, a);
    try checkRestorableFormat(absent_dir, a);
    try writeTestFile(a, absent_dir, "meta.json", "{\"model\":\"m\",\"message_count\":1}\n");
    try checkWritableFormat(absent_dir, a);
    try checkRestorableFormat(absent_dir, a);
}

test "writer and claim refuse to emit meta.json exceeding MAX_META_BYTES without mutating transcript.jsonl" {
    const a = std.testing.allocator;
    const tmp_home = blk_home: {
        var _tb: [512]u8 = undefined;
        break :blk_home try std.fmt.allocPrint(a, "{s}/cc-zig-transcript-meta-cap-{d}", .{ @import("metacodes-base").tools.test_tmp.dir(&_tb), util_time.nowMs() });
    };
    defer {
        util_fs.testing.rmrfBestEffort(tmp_home);
        a.free(tmp_home);
    }

    const prefix = "{\"format_version\":1,\"writer_product\":\"a\",\"kernel_version\":\"0.1.0\",\"model\":\"m\",\"last_modified_ns\":1,\"message_count\":1,\"title_guess\":\"hi\",\"compact_boundary\":0,\"compact_summary\":null,\"extra_pad\":\"";
    const suffix = "\"}\n";
    const pad_len = MAX_META_BYTES - prefix.len - suffix.len;
    const exact_meta = try a.alloc(u8, MAX_META_BYTES);
    defer a.free(exact_meta);
    @memcpy(exact_meta[0..prefix.len], prefix);
    @memset(exact_meta[prefix.len .. prefix.len + pad_len], 'x');
    @memcpy(exact_meta[prefix.len + pad_len ..], suffix);

    const long_product = "p" ** 128;
    const initial_transcript = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"hi\"}]}\n";

    const sid = genSessionId();
    const dir = try sessionDir(a, .{ .path = tmp_home }, "/dummy", sid);
    defer a.free(dir);
    try util_fs.mkdirParents(dir);
    try writeTestFile(a, dir, "meta.json", exact_meta);
    try writeTestFile(a, dir, "transcript.jsonl", initial_transcript);

    try checkWritableFormat(dir, a);

    var conv = Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "hi");
    try conv.appendText(.assistant, "must not be written");

    {
        var writer = try Writer.init(a, "/dummy", .{ .path = tmp_home }, "m", sid);
        defer writer.deinit();
        writer.setWriterProduct(long_product);
        writer.flushed_count = 1;
        try std.testing.expectEqual(FlushOutcome{ .failed = .io_error }, writer.flushWithOutcome(&conv));
    }

    const t_after_writer = try readFileForTest(a, dir, "transcript.jsonl");
    defer a.free(t_after_writer);
    try std.testing.expectEqualStrings(initial_transcript, t_after_writer);
    const m_after_writer = try readMetaForTest(a, dir);
    defer a.free(m_after_writer);
    try std.testing.expectEqualStrings(exact_meta, m_after_writer);

    {
        var claim = try Claim.acquire(a, dir);
        defer claim.release();
        claim.setWriterProduct(long_product);
        try std.testing.expectError(error.MetaTooLarge, claim.writeMeta("m", &conv));
        try std.testing.expectError(error.MetaTooLarge, claim.appendMissing("m", &conv, 1));
        try std.testing.expectError(error.MetaTooLarge, claim.writeInitial("m", &conv));
    }

    const t_after_claim = try readFileForTest(a, dir, "transcript.jsonl");
    defer a.free(t_after_claim);
    try std.testing.expectEqualStrings(initial_transcript, t_after_claim);
    const m_after_claim = try readMetaForTest(a, dir);
    defer a.free(m_after_claim);
    try std.testing.expectEqualStrings(exact_meta, m_after_claim);
}

test "future format read-only load preserves unrecognized JSON object records in position" {
    const a = std.testing.allocator;
    const tmp_home = blk_home: {
        var _tb: [512]u8 = undefined;
        break :blk_home try std.fmt.allocPrint(a, "{s}/cc-zig-transcript-future-rec-{d}", .{ @import("metacodes-base").tools.test_tmp.dir(&_tb), util_time.nowMs() });
    };
    defer {
        util_fs.testing.rmrfBestEffort(tmp_home);
        a.free(tmp_home);
    }
    const dir = try sessionDir(a, .{ .path = tmp_home }, "/dummy", genSessionId());
    defer a.free(dir);
    try util_fs.mkdirParents(dir);

    const meta_body = "{\"format_version\":2,\"writer_product\":\"metacodes\",\"kernel_version\":\"2.0.0\",\"model\":\"m\",\"last_modified_ns\":1,\"message_count\":3,\"title_guess\":\"hi\",\"compact_boundary\":0,\"compact_summary\":null}\n";
    const transcript_body =
        "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"first\"}]}\n" ++
        "{\"kind\":\"future_event\",\"seq\":2,\"payload\":{\"x\":1}}\n" ++
        "{\"role\":\"assistant\",\"blocks\":[{\"type\":\"text\",\"text\":\"third\"}]}\n";
    {
        const mpath = try std.fmt.allocPrint(a, "{s}/meta.json\x00", .{dir});
        defer a.free(mpath);
        const fd = pfs.open(@ptrCast(mpath.ptr), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
        if (fd < 0) return error.OpenFailed;
        defer _ = pfs.close(fd);
        _ = pfs.write(fd, meta_body);
    }
    {
        const tpath = try std.fmt.allocPrint(a, "{s}/transcript.jsonl\x00", .{dir});
        defer a.free(tpath);
        const fd = pfs.open(@ptrCast(tpath.ptr), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
        if (fd < 0) return error.OpenFailed;
        defer _ = pfs.close(fd);
        _ = pfs.write(fd, transcript_body);
    }

    var conv = Conversation.init(a);
    defer conv.deinit();
    try loadTranscript(&conv, dir, a);
    try std.testing.expectEqual(@as(usize, 3), conv.len());
    try std.testing.expectEqualStrings("first", conv.messages.items[0].blocks[0].text);
    try std.testing.expectEqual(@as(usize, 1), conv.messages.items[1].blocks.len);
    try std.testing.expect(conv.messages.items[1].blocks[0] == .unknown);
    try std.testing.expectEqualStrings("{\"type\":\"unknown_record\",\"record\":{\"kind\":\"future_event\",\"seq\":2,\"payload\":{\"x\":1}}}", conv.messages.items[1].blocks[0].unknown);
    try std.testing.expectEqualStrings("third", conv.messages.items[2].blocks[0].text);
}

test "origin round-trip: a host message keeps its origin, older and participant records load as participant" {
    const a = std.testing.allocator;
    var home_buf: [512]u8 = undefined;
    const tmp_home = util_fs.testing.perPidDir(&home_buf, "cc-zig-transcript-origin-rt");
    util_fs.testing.rmrfBestEffort(tmp_home);
    defer util_fs.testing.rmrfBestEffort(tmp_home);

    var writer = try Writer.init(a, "/dummy/cwd", .{ .path = tmp_home }, "m", genSessionId());
    defer writer.deinit();
    var conv = Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "typed by the user");
    try conv.appendHostText("Your previous response was cut off by the token limit.");
    try conv.appendText(.assistant, "reply");
    writer.flush(&conv);

    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&path_buf, "{s}/transcript.jsonl", .{writer.dir});
    const fd = pfs.open(path.ptr, .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
    try std.testing.expect(fd >= 0);
    defer _ = pfs.close(fd);
    var read_buf: [4096]u8 = undefined;
    const bytes = read_buf[0..try readChunk(fd, &read_buf)];
    // Only the host record names its origin: a participant record is the
    // same bytes as before the field existed.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\"origin\""));
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"origin\":\"host\"") != null);

    var loaded = Conversation.init(a);
    defer loaded.deinit();
    try loadTranscript(&loaded, writer.dir, a);
    try std.testing.expectEqual(@as(usize, 3), loaded.len());
    try std.testing.expectEqual(msg_mod.Message.Origin.participant, loaded.messages.items[0].origin);
    try std.testing.expectEqual(msg_mod.Message.Origin.host, loaded.messages.items[1].origin);
    try std.testing.expectEqual(msg_mod.Message.Origin.participant, loaded.messages.items[2].origin);

    const old = try parseMessageLine("{\"role\":\"user\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"hi\"}]}", a);
    defer old.deinit(a);
    try std.testing.expectEqual(msg_mod.Message.Origin.participant, old.origin);
    const future_origin = try parseMessageLine("{\"role\":\"user\",\"origin\":\"system\",\"blocks\":[]}", a);
    defer future_origin.deinit(a);
    try std.testing.expectEqual(msg_mod.Message.Origin.host, future_origin.origin);
    try std.testing.expectEqualStrings("system", future_origin.unknown_origin);
    try std.testing.expectError(error.InvalidTranscript, parseMessageLine("{\"role\":\"user\",\"origin\":true,\"blocks\":[]}", a));
}

test "flushWithOutcome reports written, permission_denied, path_not_found, and recovers on retry" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const root: StateRoot = .{ .path = root_buf[0..root_len] };

    const sid = genSessionId();
    var writer = try Writer.init(a, "/dummy/cwd", root, "m", sid);
    defer writer.deinit();
    var conv = Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "first");
    try std.testing.expectEqual(FlushOutcome.written, writer.flushWithOutcome(&conv));
    try std.testing.expectEqual(Writer.FD_UNSET, writer.fd);

    const is_windows = @import("builtin").os.tag == .windows;
    if (!is_windows and std.c.geteuid() != 0) {
        const dir_z = try a.dupeZ(u8, writer.dir);
        defer a.free(dir_z);
        try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(dir_z.ptr, 0o555));
        defer _ = pfs.chmod(dir_z.ptr, 0o700);
        try conv.appendText(.assistant, "blocked");
        try std.testing.expectEqual(FlushOutcome{ .failed = .permission_denied }, writer.flushWithOutcome(&conv));
        try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(dir_z.ptr, 0o700));
        try std.testing.expectEqual(FlushOutcome.written, writer.flushWithOutcome(&conv));
        try std.testing.expectEqual(Writer.FD_UNSET, writer.fd);
    }

    try std.testing.expectError(error.SessionOpen, deleteSession(a, root, "/dummy/cwd", sid));
    writer.session_lock.release();
    try deleteSession(a, root, "/dummy/cwd", sid);
    try conv.appendText(.user, "after delete");
    try std.testing.expectEqual(FlushOutcome{ .failed = .path_not_found }, writer.flushWithOutcome(&conv));
}

const FullDisk = struct {
    var room: usize = 0;

    fn write(fd: pfs.Fd, bytes: []const u8) error{ NoSpace, WriteFailed }!void {
        const fits = @min(room, bytes.len);
        if (!pfs.writeAll(fd, bytes[0..fits])) return error.WriteFailed;
        room -= fits;
        if (fits < bytes.len) return error.NoSpace;
    }

    fn keepSize(_: pfs.Fd, _: u64) error{ResizeFailed}!void {
        return error.ResizeFailed;
    }

    fn fill(left: usize) void {
        room = left;
        testing_hooks.write = write;
    }

    fn empty() void {
        testing_hooks.write = null;
        testing_hooks.set_size = null;
    }
};

test "a turn that did not fit on the disk is taken back whole, and the next save writes every turn that is missing" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root: StateRoot = .{ .path = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)] };
    var writer = try Writer.init(a, "/dummy/cwd", root, "m", genSessionId());
    defer writer.deinit();
    var conv = Conversation.init(a);
    defer conv.deinit();
    defer FullDisk.empty();
    try conv.appendText(.user, "question 1");
    try conv.appendText(.assistant, "answer 1");
    try std.testing.expectEqual(FlushOutcome.written, writer.flushWithOutcome(&conv));
    const lines = try readFileForTest(a, writer.dir, "transcript.jsonl");
    defer a.free(lines);
    const meta = try readFileForTest(a, writer.dir, "meta.json");
    defer a.free(meta);
    const saved_as = writer.contentId().?;

    try conv.appendText(.user, "question 2");
    try conv.appendText(.assistant, "answer 2");
    for ([_]usize{ 0, 10, 100 }) |room| {
        errdefer std.debug.print("room for {d} bytes\n", .{room});
        FullDisk.fill(room);
        try std.testing.expectEqual(FlushOutcome{ .failed = .no_space }, writer.flushWithOutcome(&conv));
        try std.testing.expect(!writer.needs_repair);
        try std.testing.expect(saved_as.eql(writer.contentId().?));
        for ([_][]const u8{ "transcript.jsonl", "meta.json" }, [_][]const u8{ lines, meta }) |name, earlier| {
            const now = try readFileForTest(a, writer.dir, name);
            defer a.free(now);
            try std.testing.expectEqualStrings(earlier, now);
        }
    }
    try conv.appendText(.user, "question 3");
    try conv.appendText(.assistant, "answer 3");
    FullDisk.fill(10);
    try std.testing.expectEqual(FlushOutcome{ .failed = .no_space }, writer.flushWithOutcome(&conv));
    FullDisk.empty();
    try std.testing.expectEqual(FlushOutcome.written, writer.flushWithOutcome(&conv));
    try expectSavedWhole(&writer, &conv);

    try conv.appendText(.user, "question 4");
    try conv.appendText(.assistant, "answer 4");
    const shorter = try readFileForTest(a, writer.dir, "transcript.jsonl");
    defer a.free(shorter);
    FullDisk.fill(10);
    testing_hooks.set_size = FullDisk.keepSize;
    try std.testing.expectEqual(FlushOutcome{ .failed = .no_space }, writer.flushWithOutcome(&conv));
    try std.testing.expect(writer.needs_repair);
    const torn = try readFileForTest(a, writer.dir, "transcript.jsonl");
    defer a.free(torn);
    try std.testing.expectEqual(shorter.len + 10, torn.len);
    FullDisk.fill(shorter.len);
    try std.testing.expectEqual(FlushOutcome{ .failed = .no_space }, writer.flushWithOutcome(&conv));
    try std.testing.expectError(error.OpenFailed, readFileForTest(a, writer.dir, "transcript.jsonl.tmp"));
    FullDisk.empty();
    try std.testing.expectEqual(FlushOutcome.written, writer.flushWithOutcome(&conv));
    try expectSavedWhole(&writer, &conv);
}

fn appendToolRound(conversation: *Conversation, id: []const u8, content: []const u8) !void {
    var call = [_]msg_mod.Block{.{ .tool_use = .{ .id = id, .name = "Bash", .input = "{}" } }};
    try conversation.append(try (msg_mod.Message{ .role = .assistant, .blocks = &call }).dupe(conversation.allocator));
    var result = [_]msg_mod.Block{.{ .tool_result = .{ .tool_use_id = id, .content = content, .is_error = false } }};
    try conversation.append(try (msg_mod.Message{ .role = .user, .blocks = &result }).dupe(conversation.allocator));
}

test "once the disk is full a run saves nothing more until it ends, and the next run saves as it goes" {
    var rig: ContentRig = undefined;
    try rig.init();
    defer rig.deinit();
    defer FullDisk.empty();
    const conv = &rig.conversation;
    var saves: RunSaves = .{ .writer = &rig.writer };
    const hook = saves.hook();
    try conv.appendText(.user, "plant a tree");
    hook.save(conv, .before_request);
    try expectSavedWhole(&rig.writer, conv);
    const saved_as = rig.writer.contentId().?;
    const lines = try readFileForTest(std.testing.allocator, rig.writer.dir, "transcript.jsonl");
    defer std.testing.allocator.free(lines);

    try appendToolRound(conv, "t1", "planted");
    FullDisk.fill(10);
    hook.save(conv, .before_tools);
    try std.testing.expect(saves.stopped);
    FullDisk.empty();
    for (std.enums.values(run_save.Point)) |point| hook.save(conv, point);
    const kept = try readFileForTest(std.testing.allocator, rig.writer.dir, "transcript.jsonl");
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings(lines, kept);
    try std.testing.expect(saved_as.eql(rig.writer.contentId().?));
    const before = try fileIdentity(std.testing.allocator, rig.writer.dir, "transcript.jsonl");
    _ = try rig.flush();
    try expectSavedWhole(&rig.writer, conv);
    try std.testing.expectEqual(before.inode, (try fileIdentity(std.testing.allocator, rig.writer.dir, "transcript.jsonl")).inode);

    var next: RunSaves = .{ .writer = &rig.writer };
    try conv.appendText(.user, "and another");
    next.hook().save(conv, .before_request);
    try std.testing.expect(!next.stopped);
    try expectSavedWhole(&rig.writer, conv);
}

test "a save during a run that finds the session file locked leaves the writer as it was, and the next one appends" {
    const a = std.testing.allocator;
    var rig: ContentRig = undefined;
    try rig.init();
    defer rig.deinit();
    const conv = &rig.conversation;
    const writer = &rig.writer;
    var saves: RunSaves = .{ .writer = writer };
    const hook = saves.hook();
    try conv.appendText(.user, "plant a tree");
    hook.save(conv, .before_request);
    const saved_as = writer.contentId().?;
    const before = try fileIdentity(a, writer.dir, "transcript.jsonl");
    try appendToolRound(conv, "t1", "planted");
    {
        const path = try std.fmt.allocPrint(a, "{s}/transcript.jsonl", .{writer.dir});
        defer a.free(path);
        var lock = try file_lock.acquire(path, .{});
        defer lock.release();
        const started = util_time.nowMs();
        hook.save(conv, .before_tools);
        const waited = util_time.nowMs() - started;
        errdefer std.debug.print("waited {d} ms\n", .{waited});
        try std.testing.expect(waited >= RunSaves.LOCK_WAIT_MS - 50 and waited < 5_000);
        try std.testing.expect(!saves.stopped and !writer.needs_repair and !writer.meta_owed);
        try std.testing.expectEqual(@as(usize, 1), writer.flushed_count);
        try std.testing.expect(saved_as.eql(writer.contentId().?));
        try std.testing.expectEqual(before, try fileIdentity(a, writer.dir, "transcript.jsonl"));
        try std.testing.expectError(error.OpenFailed, readFileForTest(a, writer.dir, "meta.json.tmp"));
    }
    try appendToolRound(conv, "t2", "watered");
    hook.save(conv, .before_request);
    try std.testing.expectEqual(before.inode, (try fileIdentity(a, writer.dir, "transcript.jsonl")).inode);
    try expectSavedWhole(writer, conv);
}

test "a save during a run waits no longer for a writer that is busy with the session's title" {
    var rig: ContentRig = undefined;
    try rig.init();
    defer rig.deinit();
    try rig.conversation.appendText(.user, "plant a tree");
    rig.writer.flush_mutex.lock();
    const outcome = rig.writer.flushDuringRun(&rig.conversation, 20);
    rig.writer.flush_mutex.unlock();
    try std.testing.expectEqual(Writer.RunFlush.lock_busy, outcome);
    try std.testing.expectEqual(Writer.RunFlush.written, rig.writer.flushDuringRun(&rig.conversation, 20));
    try std.testing.expectEqual(Writer.RunFlush.nothing_new, rig.writer.flushDuringRun(&rig.conversation, 20));
    try expectSavedWhole(&rig.writer, &rig.conversation);
}

test "a picture that no accepted request has carried is not saved during a run, whether the user or a tool gave it" {
    const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";
    const from_tool = "{\"type\":\"image\",\"media_type\":\"image/png\",\"data\":\"" ++ png ++ "\"}";
    try std.testing.expect(extractImageResult(from_tool) != null);
    for ([_]bool{ false, true }) |by_tool| {
        errdefer std.debug.print("by a tool: {}\n", .{by_tool});
        var rig: ContentRig = undefined;
        try rig.init();
        defer rig.deinit();
        const conv = &rig.conversation;
        var saves: RunSaves = .{ .writer = &rig.writer };
        const hook = saves.hook();
        if (by_tool) {
            try conv.appendText(.user, "look at the tree");
            try appendToolRound(conv, "t1", from_tool);
        } else try conv.appendUserParts(&.{ .{ .text = "look at the tree" }, .{ .image = .{ .media_type = "image/png", .data = png } } });
        hook.save(conv, .before_request);
        try std.testing.expectEqual(@as(usize, 0), rig.writer.flushed_count);
        conv.markDelivered(.{ .image_placeholder_ids = &.{} });
        hook.save(conv, .request_accepted);
        try expectSavedWhole(&rig.writer, conv);
        var reopened = Conversation.init(std.testing.allocator);
        defer reopened.deinit();
        try loadTranscript(&reopened, rig.writer.dir, std.testing.allocator);
        try std.testing.expect(reopened.messages.items[conv.messages.items.len - 1].delivered);
        try std.testing.expectEqual(@as(usize, 0), reopened.nonTrimmableImageBytes());
    }
}

test "a turn whose meta.json cannot be replaced stays in the conversation, and the next save only brings meta.json up to date" {
    const a = std.testing.allocator;
    defer testing_hooks.meta_stops_at = null;
    for (std.enums.values(MetaStep)) |step| for ([_]bool{ false, true }) |first_save| {
        errdefer std.debug.print("meta.json stops at {s}, first save {}\n", .{ @tagName(step), first_save });
        var rig: ContentRig = undefined;
        try rig.init();
        defer rig.deinit();
        const writer = &rig.writer;
        const conv = &rig.conversation;
        if (!first_save) {
            try conv.appendText(.user, "question 1");
            try conv.appendText(.assistant, "answer 1");
            _ = try rig.flush();
        }
        try conv.appendText(.user, "question 2");
        try conv.appendText(.assistant, "answer 2");
        testing_hooks.meta_stops_at = step;
        const reason: FlushError = if (step == .rename) .permission_denied else .no_space;
        for (0..2) |_| {
            const outcome = writer.flushWithOutcome(conv);
            try expectTranscript(writer, conv);
            try std.testing.expectEqual(FlushOutcome{ .meta_failed = reason }, outcome);
            try std.testing.expect(!writer.needs_repair and writer.meta_owed);
            try std.testing.expect(writer.contentId().?.eql(try rig.onDisk()));
            try std.testing.expectError(error.OpenFailed, readFileForTest(a, writer.dir, "meta.json.tmp"));
        }
        const before = try fileIdentity(a, writer.dir, "transcript.jsonl");
        testing_hooks.meta_stops_at = null;
        writer.settleMeta(conv);
        try std.testing.expect(!writer.meta_owed);
        try std.testing.expectEqual(before, try fileIdentity(a, writer.dir, "transcript.jsonl"));
        try expectSavedWhole(writer, conv);
        try std.testing.expect(writer.contentId().?.eql(try rig.onDisk()));
        const meta = try readSessionMeta(writer.dir, a);
        defer meta.deinit(a);
        try std.testing.expectEqual(conv.messages.items.len, meta.message_count);

        testing_hooks.meta_stops_at = step;
        try conv.appendText(.user, "question 3");
        try std.testing.expectEqual(FlushOutcome{ .meta_failed = reason }, writer.flushWithOutcome(conv));
        testing_hooks.meta_stops_at = null;
        try conv.appendText(.assistant, "answer 3");
        _ = try rig.flush();
        try expectSavedWhole(writer, conv);
    };
}

test "a rewrite waits for meta.json: nothing changes when it cannot be written out, and only its rename is left to fail afterwards" {
    const a = std.testing.allocator;
    defer testing_hooks.meta_stops_at = null;
    for (std.enums.values(MetaStep)) |step| {
        errdefer std.debug.print("meta.json stops at {s}\n", .{@tagName(step)});
        var rig: ContentRig = undefined;
        try rig.init();
        defer rig.deinit();
        const writer = &rig.writer;
        const conv = &rig.conversation;
        for (0..4) |_| try conv.appendText(.user, "said before");
        const saved_as = try rig.flush();
        const lines = try readFileForTest(a, writer.dir, "transcript.jsonl");
        defer a.free(lines);
        const meta = try readFileForTest(a, writer.dir, "meta.json");
        defer a.free(meta);

        try conv.restoreCompactState(3, "what was said before");
        conv.shrink_epoch +%= 1;
        try conv.appendText(.assistant, "said after");
        testing_hooks.meta_stops_at = step;
        const outcome = writer.flushWithOutcome(conv);
        if (step == .rename) {
            try std.testing.expectEqual(FlushOutcome{ .meta_failed = .permission_denied }, outcome);
            try expectTranscript(writer, conv);
            try std.testing.expect(!writer.needs_repair);
        } else {
            try std.testing.expectEqual(FlushOutcome{ .failed = .no_space }, outcome);
            const kept = try readFileForTest(a, writer.dir, "transcript.jsonl");
            defer a.free(kept);
            try std.testing.expectEqualStrings(lines, kept);
            try std.testing.expect(saved_as.eql(writer.contentId().?));
        }
        const kept_meta = try readFileForTest(a, writer.dir, "meta.json");
        defer a.free(kept_meta);
        try std.testing.expectEqualStrings(meta, kept_meta);
        try std.testing.expect(writer.contentId().?.eql(try rig.onDisk()));
        for ([_][]const u8{ "meta.json.tmp", "transcript.jsonl.tmp" }) |name| try std.testing.expectError(error.OpenFailed, readFileForTest(a, writer.dir, name));

        testing_hooks.meta_stops_at = null;
        _ = try rig.flush();
        try expectSavedWhole(writer, conv);
        var reopened = Conversation.init(a);
        defer reopened.deinit();
        try loadTranscript(&reopened, writer.dir, a);
        try std.testing.expectEqual(@as(usize, 3), reopened.compact_boundary);
        try std.testing.expectEqualStrings("what was said before", reopened.compact_summary.?);
    }
}

test "a rewrite that cannot replace the transcript closes its file once, changes nothing, and the next one succeeds" {
    const a = std.testing.allocator;
    const Refusal = struct {
        var closed_before: bool = false;

        fn refuse(fd: pfs.Fd) error{AccessDenied}!void {
            closed_before = fd == Writer.FD_UNSET;
            return error.AccessDenied;
        }
    };
    var rig: ContentRig = undefined;
    try rig.init();
    defer rig.deinit();
    try rig.conversation.appendText(.user, "said before");
    const saved_as = try rig.flush();
    rig.conversation.shrink_epoch +%= 1;
    try rig.conversation.appendText(.assistant, "said after");
    testing_hooks.before_replace = Refusal.refuse;
    defer testing_hooks.before_replace = null;
    try std.testing.expectEqual(FlushOutcome{ .failed = .permission_denied }, rig.writer.flushWithOutcome(&rig.conversation));
    testing_hooks.before_replace = null;
    try std.testing.expect(Refusal.closed_before);
    try std.testing.expectEqual(Writer.FD_UNSET, rig.writer.fd);
    try std.testing.expect(saved_as.eql(try rig.onDisk()) and saved_as.eql(rig.writer.contentId().?));
    for ([_][]const u8{ "meta.json.tmp", "transcript.jsonl.tmp" }) |name| try std.testing.expectError(error.OpenFailed, readFileForTest(a, rig.writer.dir, name));
    _ = try rig.flush();
    try expectSavedWhole(&rig.writer, &rig.conversation);
}

test "pure-projection compaction persists meta.json when free space fits meta but not a transcript copy" {
    const a = std.testing.allocator;
    defer FullDisk.empty();
    defer testing_hooks.meta_stops_at = null;
    var rig: ContentRig = undefined;
    try rig.init();
    defer rig.deinit();

    const payload = try a.alloc(u8, 4096);
    defer a.free(payload);
    @memset(payload, 'a');
    for (0..16) |_| {
        try rig.conversation.appendText(.user, payload);
        try rig.conversation.appendText(.assistant, payload);
    }
    _ = try rig.flush();
    const before_identity = try fileIdentity(a, rig.writer.dir, "transcript.jsonl");

    var preview = try rig.conversation.cloneForCompactPreview(a, 4);
    defer preview.deinit();
    const Summarizer = struct {
        allocator: std.mem.Allocator,
        fn summarize(self: *@This(), _: []const msg_mod.Message) ?[]u8 {
            return self.allocator.dupe(u8, "compacted summary text") catch null;
        }
    };
    var summarizer = Summarizer{ .allocator = a };
    _ = try preview.conversation.compactWithSummaryReport(4, &summarizer, Summarizer.summarize);
    try std.testing.expect(rig.conversation.replaceWithOwnedIfSuffixUnchanged(&preview.suffix, &preview.conversation));

    FullDisk.fill(16 * 1024);
    const outcome = rig.writer.flushWithOutcome(&rig.conversation);
    FullDisk.empty();
    try std.testing.expectEqual(FlushOutcome.written, outcome);
    try std.testing.expect(!rig.writer.needs_repair);
    try std.testing.expectEqual(before_identity, try fileIdentity(a, rig.writer.dir, "transcript.jsonl"));
    for ([_][]const u8{ "meta.json.tmp", "transcript.jsonl.tmp" }) |name| {
        try std.testing.expectError(error.OpenFailed, readFileForTest(a, rig.writer.dir, name));
    }

    var reopened = Conversation.init(a);
    defer reopened.deinit();
    try loadTranscript(&reopened, rig.writer.dir, a);
    try std.testing.expectEqual(rig.conversation.compact_boundary, reopened.compact_boundary);
    try std.testing.expectEqualStrings("compacted summary text", reopened.compact_summary.?);

    try rig.conversation.restoreCompactState(rig.conversation.compact_boundary, "second summary");
    testing_hooks.meta_stops_at = .write;
    const zero_space = rig.writer.flushWithOutcome(&rig.conversation);
    testing_hooks.meta_stops_at = null;
    try std.testing.expectEqual(FlushOutcome{ .failed = .no_space }, zero_space);
    try std.testing.expect(!rig.writer.needs_repair);
    try std.testing.expectError(error.OpenFailed, readFileForTest(a, rig.writer.dir, "meta.json.tmp"));
}

test "failed meta-only compaction marks meta_owed so settleMeta persists meta.json once space returns" {
    const a = std.testing.allocator;
    defer testing_hooks.meta_stops_at = null;
    var rig: ContentRig = undefined;
    try rig.init();
    defer rig.deinit();

    for (0..4) |_| {
        try rig.conversation.appendText(.user, "question");
        try rig.conversation.appendText(.assistant, "answer");
    }
    const before = try rig.flush();

    try rig.conversation.restoreCompactState(4, "deferred summary");
    testing_hooks.meta_stops_at = .write;
    const failed = rig.writer.flushWithOutcome(&rig.conversation);
    testing_hooks.meta_stops_at = null;
    try std.testing.expectEqual(FlushOutcome{ .failed = .no_space }, failed);
    try std.testing.expect(rig.writer.meta_owed);
    try std.testing.expect(!rig.writer.needs_repair);
    try std.testing.expect(rig.writer.contentId().?.eql(before));
    try std.testing.expect(before.eql(try rig.onDisk()));

    rig.writer.settleMeta(&rig.conversation);
    try std.testing.expect(!rig.writer.meta_owed);
    const settled = rig.writer.contentId().?;
    try std.testing.expect(!settled.eql(before));
    try std.testing.expect(settled.eql(try rig.onDisk()));

    var reopened = Conversation.init(a);
    defer reopened.deinit();
    try loadTranscript(&reopened, rig.writer.dir, a);
    try std.testing.expectEqual(@as(usize, 4), reopened.compact_boundary);
    try std.testing.expectEqualStrings("deferred summary", reopened.compact_summary.?);

    try rig.conversation.restoreCompactState(4, "retried after rename error");
    testing_hooks.meta_stops_at = .rename;
    const rename_failed = rig.writer.flushWithOutcome(&rig.conversation);
    testing_hooks.meta_stops_at = null;
    try std.testing.expectEqual(FlushOutcome{ .failed = .permission_denied }, rename_failed);
    try std.testing.expect(rig.writer.meta_owed);
    try std.testing.expect(!rig.writer.needs_repair);

    rig.writer.settleMeta(&rig.conversation);
    try std.testing.expect(!rig.writer.meta_owed);

    var reopened_after_rename = Conversation.init(a);
    defer reopened_after_rename.deinit();
    try loadTranscript(&reopened_after_rename, rig.writer.dir, a);
    try std.testing.expectEqualStrings("retried after rename error", reopened_after_rename.compact_summary.?);
}

test "writeDurableFile removes its tmp file on write failure" {
    const a = std.testing.allocator;
    defer FullDisk.empty();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(std.testing.io, &dir_buf)];

    try writeTestFile(a, dir, "transcript.jsonl", "original\n");
    FullDisk.fill(4);
    try std.testing.expectError(error.NoSpace, replaceTranscriptFile(dir, "original\n", "repaired longer text\n"));
    FullDisk.empty();
    try std.testing.expectError(error.OpenFailed, readFileForTest(a, dir, "transcript.jsonl.corrupt.tmp"));
    try std.testing.expectError(error.OpenFailed, readFileForTest(a, dir, "transcript.jsonl.repair.tmp"));
}

test "a meta.json.tmp left by a crash is never taken for the new meta.json" {
    const a = std.testing.allocator;
    defer testing_hooks.meta_stops_at = null;
    var rig: ContentRig = undefined;
    try rig.init();
    defer rig.deinit();
    try rig.conversation.appendText(.user, "first");
    _ = try rig.flush();
    const meta = try readFileForTest(a, rig.writer.dir, "meta.json");
    defer a.free(meta);
    for ([_]?MetaStep{ .create, null }) |step| {
        try writeTestFile(a, rig.writer.dir, "meta.json.tmp", "{\"title_guess\":\"left by a crash\",\"message_count\":99}");
        try rig.conversation.appendText(.assistant, "next");
        testing_hooks.meta_stops_at = step;
        const outcome = rig.writer.flushWithOutcome(&rig.conversation);
        try std.testing.expectEqual(step == null, outcome == .written);
        const now = try readFileForTest(a, rig.writer.dir, "meta.json");
        defer a.free(now);
        try std.testing.expect(std.mem.indexOf(u8, now, "left by a crash") == null);
        if (step != null) try std.testing.expectEqualStrings(meta, now);
    }
}

const FileIdentity = struct { inode: u64, modified_wall_ns: i128, size: u64 };

fn fileIdentity(a: std.mem.Allocator, dir: []const u8, name: []const u8) !FileIdentity {
    const path = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir, name }, 0);
    defer a.free(path);
    const fd = pfs.open(path.ptr, .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
    if (fd < 0) return error.OpenFailed;
    defer _ = pfs.close(fd);
    const info = try pfs.fileInfo(fd);
    return .{ .inode = info.inode, .modified_wall_ns = info.modified_wall_ns, .size = info.size };
}

fn expectTranscript(writer: *Writer, conversation: *const Conversation) !void {
    const a = std.testing.allocator;
    var expected: std.Io.Writer.Allocating = .init(a);
    defer expected.deinit();
    for (conversation.messages.items) |*message| {
        try Writer.renderMessageJson(&expected.writer, message);
        try expected.writer.writeByte('\n');
    }
    const saved = try readFileForTest(a, writer.dir, "transcript.jsonl");
    defer a.free(saved);
    try std.testing.expectEqualStrings(expected.written(), saved);
}

fn expectSavedWhole(writer: *Writer, conversation: *const Conversation) !void {
    const a = std.testing.allocator;
    var expected: std.Io.Writer.Allocating = .init(a);
    defer expected.deinit();
    for (conversation.messages.items) |*message| {
        try Writer.renderMessageJson(&expected.writer, message);
        try expected.writer.writeByte('\n');
    }
    const saved = try readFileForTest(a, writer.dir, "transcript.jsonl");
    defer a.free(saved);
    try std.testing.expectEqualStrings(expected.written(), saved);
    const saved_as = writer.contentId().?.version;
    try std.testing.expectEqual(@as(u64, saved.len), saved_as.transcript_bytes);
    try std.testing.expectEqualSlices(u8, &content_id.transcriptDigest(saved), &saved_as.transcript);
}

test "deleteSession refuses an idle open writer, keeps the session intact, and deletes it once the writer closes" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const root: StateRoot = .{ .path = root_buf[0..root_len] };

    const sid = genSessionId();
    var writer = try Writer.init(a, "/dummy/cwd", root, "m", sid);
    var writer_open = true;
    defer if (writer_open) writer.deinit();
    var conv = Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "idle open writer");
    try std.testing.expectEqual(FlushOutcome.written, writer.flushWithOutcome(&conv));

    const dir_copy = try a.dupe(u8, writer.dir);
    defer a.free(dir_copy);
    const transcript_path = try std.fmt.allocPrintSentinel(a, "{s}/transcript.jsonl", .{dir_copy}, 0);
    defer a.free(transcript_path);

    try std.testing.expectError(error.SessionOpen, deleteSession(a, root, "/dummy/cwd", sid));
    try std.testing.expect(pfs.exists(transcript_path.ptr));

    writer.deinit();
    writer_open = false;

    try deleteSession(a, root, "/dummy/cwd", sid);
    try std.testing.expect(!pfs.exists(transcript_path.ptr));
}

test "deleteSession refuses a session whose Run lease another holder has, keeps it whole, and deletes it without a trace once the lease is released" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const root: StateRoot = .{ .path = root_buf[0..root_len] };

    const sid = genSessionId();
    var writer = try Writer.init(a, "/dummy/cwd", root, "m", sid);
    defer writer.deinit();
    var conv = Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "a turn in another process");
    try std.testing.expectEqual(FlushOutcome.written, writer.flushWithOutcome(&conv));

    var journal = try run_journal.Journal.init(writer.dir, sid);
    var journal_open = true;
    defer if (journal_open) journal.deinit();
    try std.testing.expectError(error.SessionOpen, deleteSession(a, root, "/dummy/cwd", sid));
    const transcript_path = try std.fmt.allocPrintSentinel(a, "{s}/transcript.jsonl", .{writer.dir}, 0);
    defer a.free(transcript_path);
    try std.testing.expect(pfs.exists(transcript_path.ptr));
    try conv.appendText(.assistant, "the turn ends");
    try std.testing.expectEqual(FlushOutcome.written, writer.flushWithOutcome(&conv));

    writer.session_lock.release();
    try std.testing.expectError(error.SessionOpen, deleteSession(a, root, "/dummy/cwd", sid));

    try journal.finishRun("end_turn");
    try journal.releaseFinishedRun();
    journal.deinit();
    journal_open = false;

    try deleteSession(a, root, "/dummy/cwd", sid);
    const project = std.fs.path.dirname(writer.dir).?;
    const project_z = try a.dupeZ(u8, project);
    defer a.free(project_z);
    var it = pdir.open(project_z.ptr) orelse return error.TestUnexpectedResult;
    defer pdir.close(&it);
    while (pdir.next(&it)) |ent| {
        if (std.mem.eql(u8, ent.name, ".") or std.mem.eql(u8, ent.name, "..") or std.mem.eql(u8, ent.name, FOLDER_META_NAME)) continue;
        std.debug.print("left behind: {s}\n", .{ent.name});
        return error.TestUnexpectedResult;
    }
    try conv.appendText(.user, "after delete");
    try std.testing.expectEqual(FlushOutcome{ .failed = .path_not_found }, writer.flushWithOutcome(&conv));
    try std.testing.expect(!pfs.exists(transcript_path.ptr));
}

fn testDirEntries(a: std.mem.Allocator, path: []const u8) !std.ArrayList([]u8) {
    const path_z = try a.dupeZ(u8, path);
    defer a.free(path_z);
    var names = std.ArrayList([]u8).empty;
    errdefer testFreeDirEntries(a, &names);
    var it = pdir.open(path_z.ptr) orelse return error.TestUnexpectedResult;
    defer pdir.close(&it);
    while (pdir.next(&it)) |ent| {
        if (std.mem.eql(u8, ent.name, ".") or std.mem.eql(u8, ent.name, "..")) continue;
        try names.append(a, try a.dupe(u8, ent.name));
    }
    std.sort.heap([]u8, names.items, {}, struct {
        fn lt(_: void, l: []u8, r: []u8) bool {
            return std.mem.lessThan(u8, l, r);
        }
    }.lt);
    return names;
}

fn testFreeDirEntries(a: std.mem.Allocator, names: *std.ArrayList([]u8)) void {
    for (names.items) |name| a.free(name);
    names.deinit(a);
}

fn testExpectDirEntries(a: std.mem.Allocator, path: []const u8, expected: []const []const u8) !void {
    var names = try testDirEntries(a, path);
    defer testFreeDirEntries(a, &names);
    errdefer for (names.items) |name| std.debug.print("found in {s}: {s}\n", .{ path, name });
    try std.testing.expectEqual(expected.len, names.items.len);
    for (expected, names.items) |want, got| try std.testing.expectEqualStrings(want, got);
}

fn testSavedSession(a: std.mem.Allocator, root: StateRoot, sid: SessionId) ![]u8 {
    var writer = try Writer.init(a, "/dummy/cwd", root, "m", sid);
    defer writer.deinit();
    var conv = Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "a saved turn");
    try std.testing.expectEqual(FlushOutcome.written, writer.flushWithOutcome(&conv));
    return a.dupe(u8, writer.dir);
}

test "deleteSession leaves a writer blocked on the transcript lock no session to write into" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const root: StateRoot = .{ .path = root_buf[0..root_len] };

    const sid = genSessionId();
    var writer = try Writer.init(a, "/dummy/cwd", root, "m", sid);
    defer writer.deinit();
    var conv = Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "a turn");
    try std.testing.expectEqual(FlushOutcome.written, writer.flushWithOutcome(&conv));
    try conv.appendText(.assistant, "a reply flushed while the delete holds the lock");

    const Flusher = struct {
        var target: *Writer = undefined;
        var source: *const Conversation = undefined;
        var thread: ?std.Thread = null;
        var outcome: FlushOutcome = .written;

        fn flush() void {
            outcome = target.flushWithOutcome(source);
        }

        fn startWhileTheDeleteHoldsTheLock(_: []const u8, _: [:0]const u8) void {
            thread = std.Thread.spawn(.{}, flush, .{}) catch null;
            util_time.sleepMs(100);
        }
    };
    Flusher.target = &writer;
    Flusher.source = &conv;
    Flusher.thread = null;
    writer.session_lock.release();
    testing_hooks.before_rename = Flusher.startWhileTheDeleteHoldsTheLock;
    defer testing_hooks.before_rename = null;

    const deleted = deleteSession(a, root, "/dummy/cwd", sid);
    const thread = Flusher.thread orelse return error.TestUnexpectedResult;
    thread.join();
    try deleted;
    try std.testing.expectEqual(FlushOutcome{ .failed = .path_not_found }, Flusher.outcome);
    try testExpectDirEntries(a, std.fs.path.dirname(writer.dir).?, &.{FOLDER_META_NAME});
}

test "deleteSession that cannot move the session aside leaves it whole and listed, with no lease, lock or tombstone behind" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const root: StateRoot = .{ .path = root_buf[0..root_len] };

    const sid = genSessionId();
    const dir = try testSavedSession(a, root, sid);
    defer a.free(dir);
    var before = try testDirEntries(a, dir);
    defer testFreeDirEntries(a, &before);

    const Occupier = struct {
        var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        var path_len: usize = 0;

        fn occupyTheTombstone(_: []const u8, tombstone: [:0]const u8) void {
            var file_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
            const file = std.fmt.bufPrintZ(&file_buf, "{s}/occupied", .{tombstone}) catch return;
            util_fs.mkdirParents(tombstone) catch return;
            const fd = pfs.open(file.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
            if (fd >= 0) pfs.close(fd);
            @memcpy(path_buf[0..tombstone.len], tombstone);
            path_len = tombstone.len;
        }
    };
    Occupier.path_len = 0;
    testing_hooks.before_rename = Occupier.occupyTheTombstone;
    defer testing_hooks.before_rename = null;

    try std.testing.expectError(error.DeleteFailed, deleteSession(a, root, "/dummy/cwd", sid));
    testing_hooks.before_rename = null;
    try std.testing.expect(Occupier.path_len > 0);
    try util_fs.removeTreeNoFollow(a, Occupier.path_buf[0..Occupier.path_len], .{});

    const after = try a.alloc([]const u8, before.items.len);
    defer a.free(after);
    for (before.items, after) |name, *slot| slot.* = name;
    try testExpectDirEntries(a, dir, after);
    try testExpectDirEntries(a, std.fs.path.dirname(dir).?, &.{ sid.asSlice(), FOLDER_META_NAME });
    const listed = try listSessions("/dummy/cwd", root, a);
    defer freeSessionList(listed, a);
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try std.testing.expectEqualStrings(sid.asSlice(), listed[0].id);

    try deleteSession(a, root, "/dummy/cwd", sid);
    try testExpectDirEntries(a, std.fs.path.dirname(dir).?, &.{FOLDER_META_NAME});
}

test "a delete by content id keeps the session lock to the end; where the lock has to go first, a session opened in the gap stays whole" {
    const a = std.testing.allocator;
    const windows = @import("builtin").os.tag == .windows;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root: StateRoot = .{ .path = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)] };
    const sid = genSessionId();
    const dir = try testSavedSession(a, root, sid);
    defer a.free(dir);
    const project = std.fs.path.dirname(dir).?;
    const saved = blk: {
        var claim = try Claim.acquire(a, dir);
        defer claim.release();
        var inspected = try claim.inspect(a);
        defer inspected.deinit(a);
        break :blk inspected.present.saved.content;
    };
    const before = try snapshotDirectory(a, dir);
    defer freeSnapshot(a, before);

    const Opener = struct {
        var calls: usize = 0;
        var taken: ?session_lock.SessionLock = null;
        var refused: ?session_lock.AcquireError = null;

        fn open(session_dir: []const u8, _: [:0]const u8) void {
            calls += 1;
            taken = session_lock.SessionLock.acquireWith(session_dir, .{ .wait_ms = 0 }) catch |err| {
                refused = err;
                return;
            };
        }
    };
    Opener.calls = 0;
    Opener.taken = null;
    Opener.refused = null;
    testing_hooks.before_rename = Opener.open;
    defer testing_hooks.before_rename = null;

    var found: ContentId = .none;
    const outcome = deleteSessionIfUnchanged(a, root, null, "/dummy/cwd", sid, .{ .id = saved, .found = &found });
    testing_hooks.before_rename = null;
    try std.testing.expectEqual(@as(usize, 1), Opener.calls);
    if (!windows) {
        try std.testing.expectEqual(@as(?session_lock.AcquireError, error.SessionAlreadyOpen), Opener.refused);
        var deleted = try outcome;
        deleted.deinit(a);
        return testExpectDirEntries(a, project, &.{FOLDER_META_NAME});
    }
    var opened = Opener.taken orelse return error.TestUnexpectedResult;
    defer opened.release();
    try std.testing.expectError(error.DeleteFailed, outcome);
    try testExpectDirEntries(a, project, &.{ sid.asSlice(), FOLDER_META_NAME });
    const after = try snapshotDirectory(a, dir);
    defer freeSnapshot(a, after);
    try std.testing.expectEqual(before.len, after.len);
    for (before, after) |was, is| {
        try std.testing.expectEqualStrings(was.name, is.name);
        if (!std.mem.eql(u8, was.name, session_lock.FILE_NAME)) try std.testing.expectEqualStrings(was.bytes, is.bytes);
    }
    opened.release();
    var deleted = try deleteSessionIfUnchanged(a, root, null, "/dummy/cwd", sid, .{ .id = saved, .found = &found });
    deleted.deinit(a);
    try testExpectDirEntries(a, project, &.{FOLDER_META_NAME});
    std.debug.print("ran on Windows: a session opened in the delete gap stays whole\n", .{});
}

test "a delete waits out a short refusal of the rename and gives up when the session was written meanwhile" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root: StateRoot = .{ .path = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)] };
    defer {
        testing_hooks.rename_refusals = null;
        testing_hooks.on_rename_refusal = null;
    }

    const first = genSessionId();
    const first_dir = try testSavedSession(a, root, first);
    defer a.free(first_dir);
    const first_z = try a.dupeZ(u8, first_dir);
    defer a.free(first_z);
    testing_hooks.rename_refusals = 3;
    var deleted = try deleteSessionIfUnchanged(a, root, null, "/dummy/cwd", first, null);
    deleted.deinit(a);
    try std.testing.expectEqual(@as(?usize, 0), testing_hooks.rename_refusals);
    try std.testing.expect(!pfs.exists(first_z.ptr));

    const second = genSessionId();
    const second_dir = try testSavedSession(a, root, second);
    defer a.free(second_dir);
    const second_z = try a.dupeZ(u8, second_dir);
    defer a.free(second_z);
    const Late = struct {
        fn write(session_dir: []const u8) void {
            writeTestFile(std.testing.allocator, session_dir, "meta.json", "{\"written\":\"meanwhile\"}") catch {};
        }
    };
    testing_hooks.on_rename_refusal = Late.write;
    testing_hooks.rename_refusals = 1;
    try std.testing.expectError(error.DeleteFailed, deleteSessionIfUnchanged(a, root, null, "/dummy/cwd", second, null));
    try std.testing.expect(pfs.exists(second_z.ptr));
    try std.testing.expect(!isSessionDeleted(root.path, second.asSlice()));
}

test "a directory with an open file in it cannot be renamed on Windows, which a delete relies on" {
    const a = std.testing.allocator;
    const windows = @import("builtin").os.tag == .windows;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root: StateRoot = .{ .path = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)] };
    const dir = try testSavedSession(a, root, genSessionId());
    defer a.free(dir);
    const from = try a.dupeZ(u8, dir);
    defer a.free(from);
    const to = try std.fmt.allocPrintSentinel(a, "{s}.moved", .{dir}, 0);
    defer a.free(to);
    {
        var opened = try session_lock.SessionLock.acquire(dir);
        defer opened.release();
        try std.testing.expectEqual(windows, pfs.renameReplace(from.ptr, to.ptr) != 0);
        try std.testing.expectEqual(windows, pfs.exists(from.ptr));
        try std.testing.expectEqual(!windows, pfs.exists(to.ptr));
    }
    if (!windows) return;
    try std.testing.expectEqual(@as(c_int, 0), pfs.renameReplace(from.ptr, to.ptr));
    std.debug.print("ran on Windows: a directory with an open file refuses the rename\n", .{});
}

const TwoCopies = struct {
    const cwd = "/dummy/cwd";
    const first = "{\"role\":\"user\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"one\"}]}\n";
    const second = "{\"role\":\"assistant\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"two\"}]}\n";
    const third = "{\"role\":\"user\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"three\"}]}\n";
    const plain = meta("0", "null");

    tmp: std.testing.TmpDir,
    base_buf: [std.fs.max_path_bytes]u8,
    shared_root: []u8,
    legacy_root: []u8,
    sid: SessionId,
    shared: []u8,
    legacy: []u8,

    fn meta(comptime boundary: []const u8, comptime summary: []const u8) []const u8 {
        return "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":5,\"message_count\":2,\"title_guess\":\"one\",\"compact_boundary\":" ++ boundary ++ ",\"compact_summary\":" ++ summary ++ "}\n";
    }

    fn init(self: *TwoCopies, shared: [2][]const u8, legacy: [2][]const u8) !void {
        const a = std.testing.allocator;
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        const base = self.base_buf[0..try self.tmp.dir.realPath(std.testing.io, &self.base_buf)];
        self.shared_root = try std.fmt.allocPrint(a, "{s}/shared", .{base});
        errdefer a.free(self.shared_root);
        self.legacy_root = try std.fmt.allocPrint(a, "{s}/legacy", .{base});
        errdefer a.free(self.legacy_root);
        self.sid = genSessionId();
        self.shared = try sessionDir(a, .{ .path = self.shared_root }, cwd, self.sid);
        errdefer a.free(self.shared);
        self.legacy = try sessionDir(a, .{ .path = self.legacy_root }, cwd, self.sid);
        errdefer a.free(self.legacy);
        for ([_][]const u8{ self.shared, self.legacy }, [_][2][]const u8{ shared, legacy }) |dir, files| {
            try util_fs.mkdirParents(dir);
            try writeTestFile(a, dir, "transcript.jsonl", files[0]);
            try writeTestFile(a, dir, "meta.json", files[1]);
        }
    }

    fn deinit(self: *TwoCopies) void {
        for ([_][]u8{ self.shared, self.legacy, self.shared_root, self.legacy_root }) |path| std.testing.allocator.free(path);
        self.tmp.cleanup();
    }

    fn sharedVersion(self: *const TwoCopies) !ContentId {
        const claim: Claim = .{ .allocator = std.testing.allocator, .dir = self.shared, .lock = .{} };
        var inspected = try claim.inspect(std.testing.allocator);
        defer inspected.deinit(std.testing.allocator);
        return inspected.present.saved.content;
    }

    fn delete(self: *const TwoCopies, found: *ContentId) DeleteError!DeleteOutcome {
        const saved = self.sharedVersion() catch return error.DeleteFailed;
        return deleteSessionIfUnchanged(std.testing.allocator, .{ .path = self.shared_root }, .{ .path = self.legacy_root }, cwd, self.sid, .{ .id = saved, .found = found });
    }

    fn expectRefused(self: *const TwoCopies, expected: DeleteError) !void {
        const a = std.testing.allocator;
        const shared_before = try snapshotDirectory(a, self.shared);
        defer freeSnapshot(a, shared_before);
        const legacy_before = try snapshotDirectory(a, self.legacy);
        defer freeSnapshot(a, legacy_before);
        var found: ContentId = .none;
        try std.testing.expectError(expected, self.delete(&found));
        if (expected == error.ContentChanged) try std.testing.expect(found.eql(try self.sharedVersion()));
        const shared_after = try snapshotDirectory(a, self.shared);
        defer freeSnapshot(a, shared_after);
        const legacy_after = try snapshotDirectory(a, self.legacy);
        defer freeSnapshot(a, legacy_after);
        try expectSameSnapshot(shared_before, shared_after);
        try expectSameSnapshot(legacy_before, legacy_after);
        try std.testing.expect(!isSessionDeleted(self.shared_root, self.sid.asSlice()));
    }

    fn expectDeleted(self: *const TwoCopies) !void {
        var found: ContentId = .none;
        var outcome = try self.delete(&found);
        defer outcome.deinit(std.testing.allocator);
        try std.testing.expect(outcome.legacy_retained == null);
        try std.testing.expect(isSessionDeleted(self.shared_root, self.sid.asSlice()));
        for ([_][]const u8{ self.shared, self.legacy }) |dir| try testExpectDirEntries(std.testing.allocator, std.fs.path.dirname(dir).?, &.{});
    }
};

test "a delete by content id takes the copy in the old place along while that copy is the start of the one compared" {
    const T = TwoCopies;
    const compacted = T.meta("1", "\"short\"");
    for ([_]struct { [2][]const u8, [2][]const u8 }{
        .{ .{ T.first ++ T.second, T.plain }, .{ T.first, T.plain } },
        .{ .{ T.first ++ T.second, T.plain }, .{ T.first ++ T.second, T.plain } },
        .{ .{ T.first ++ T.second, T.plain }, .{ T.first ++ T.second[0..20], T.plain } },
        .{ .{ T.first ++ T.second, compacted }, .{ T.first ++ T.second, T.plain } },
        .{ .{ T.first ++ T.second, compacted }, .{ T.first ++ T.second, compacted } },
        .{ .{ T.first ++ T.second ++ T.third, T.meta("2", "\"later\"") }, .{ T.first ++ T.second, compacted } },
    }) |copies| {
        var rig: T = undefined;
        try rig.init(copies[0], copies[1]);
        defer rig.deinit();
        try rig.expectDeleted();
    }
}

test "a delete by content id removes neither copy when the one in the old place is longer or went another way" {
    const T = TwoCopies;
    for ([_]struct { [2][]const u8, [2][]const u8 }{
        .{ .{ T.first, T.plain }, .{ T.first ++ T.second, T.plain } },
        .{ .{ T.first ++ T.second, T.plain }, .{ T.first ++ T.third, T.plain } },
        .{ .{ T.first ++ T.second, T.plain }, .{ T.third, T.plain } },
        .{ .{ T.first ++ T.second, T.plain }, .{ T.first ++ T.second, T.meta("1", "\"short\"") } },
        .{ .{ T.first ++ T.second, T.meta("1", "\"other\"") }, .{ T.first ++ T.second, T.meta("1", "\"short\"") } },
    }) |copies| {
        var rig: T = undefined;
        try rig.init(copies[0], copies[1]);
        defer rig.deinit();
        try rig.expectRefused(error.ContentChanged);
        var outcome = try deleteSessionEverywhere(std.testing.allocator, .{ .path = rig.shared_root }, .{ .path = rig.legacy_root }, T.cwd, rig.sid);
        defer outcome.deinit(std.testing.allocator);
        for ([_][]const u8{ rig.shared, rig.legacy }) |dir| try std.testing.expect(!hasTranscriptFile(dir));
    }
}

test "a delete by content id removes neither copy when the one in the old place cannot be read or compared" {
    const T = TwoCopies;
    for ([_][2][]const u8{
        .{ T.first ++ "not a record\n", T.plain },
        .{ T.first, "not json\n" },
    }) |legacy| {
        var rig: T = undefined;
        try rig.init(.{ T.first ++ T.second, T.plain }, legacy);
        defer rig.deinit();
        try rig.expectRefused(error.DeleteFailed);
    }
    if (@import("builtin").os.tag == .windows or std.c.geteuid() == 0) return;
    var rig: T = undefined;
    try rig.init(.{ T.first ++ T.second, T.plain }, .{ T.first, T.plain });
    defer rig.deinit();
    const a = std.testing.allocator;
    const sealed = try std.fmt.allocPrintSentinel(a, "{s}/transcript.jsonl", .{rig.legacy}, 0);
    defer a.free(sealed);
    const shared_before = try snapshotDirectory(a, rig.shared);
    defer freeSnapshot(a, shared_before);
    const legacy_before = try snapshotDirectory(a, rig.legacy);
    defer freeSnapshot(a, legacy_before);
    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(sealed.ptr, 0));
    var found: ContentId = .none;
    const refused = rig.delete(&found);
    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(sealed.ptr, 0o600));
    try std.testing.expectError(error.DeleteFailed, refused);
    const shared_after = try snapshotDirectory(a, rig.shared);
    defer freeSnapshot(a, shared_after);
    const legacy_after = try snapshotDirectory(a, rig.legacy);
    defer freeSnapshot(a, legacy_after);
    try expectSameSnapshot(shared_before, shared_after);
    try expectSameSnapshot(legacy_before, legacy_after);
}

test "a delete by content id removes neither copy while the one in the old place is open or being handed over" {
    const T = TwoCopies;
    var rig: T = undefined;
    try rig.init(.{ T.first ++ T.second, T.plain }, .{ T.first, T.plain });
    defer rig.deinit();
    {
        var held = try session_lock.SessionLock.acquire(rig.legacy);
        defer held.release();
        try rig.expectRefused(error.SessionOpen);
    }
    const request = try session_handoff.submit(rig.legacy, .init("metawork"));
    try rig.expectRefused(error.HandoffInProgress);
    session_handoff.withdraw(rig.legacy, request);
    try rig.expectDeleted();
}

test "a delete by content id takes an old place that is only another name of the shared one for one copy" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const T = TwoCopies;
    var rig: T = undefined;
    try rig.init(.{ T.first ++ T.second, T.plain }, .{ T.third, T.plain });
    defer rig.deinit();
    try std.Io.Dir.cwd().deleteTree(std.testing.io, rig.legacy_root);
    try std.Io.Dir.cwd().symLink(std.testing.io, rig.shared_root, rig.legacy_root, .{ .is_directory = true });
    try rig.expectDeleted();
}

test "a session deleted by one application stays deleted for another that still has the original in its own old place" {
    const a = std.testing.allocator;
    const T = TwoCopies;
    for ([_]bool{ false, true }) |by_content_id| {
        var rig: T = undefined;
        try rig.init(.{ T.first ++ T.second, T.plain }, .{ T.first ++ T.second ++ T.third, T.plain });
        defer rig.deinit();
        const kept = try snapshotDirectory(a, rig.legacy);
        defer freeSnapshot(a, kept);
        const shared: StateRoot = .{ .path = rig.shared_root };
        const owner: StateRoot = .{ .path = rig.legacy_root };
        var found: ContentId = .none;
        const expected: ?ExpectedContent = if (by_content_id) .{ .id = try rig.sharedVersion(), .found = &found } else null;
        var outcome = try deleteSessionIfUnchanged(a, shared, null, T.cwd, rig.sid, expected);
        outcome.deinit(a);

        const listed = try listSessionsMerged(T.cwd, shared, owner, a);
        defer freeSessionList(listed, a);
        try std.testing.expectEqual(@as(usize, 0), listed.len);
        try std.testing.expect((try resolveExistingSessionDirWithLegacyRoot(a, shared, owner, T.cwd, rig.sid)) == null);
        const migrate = @import("session_migrate.zig");
        for (0..2) |_| {
            var moved = try migrate.runStartupMigration(a, rig.legacy_root, rig.shared_root);
            defer moved.deinit(a);
            try std.testing.expect(!hasTranscriptFile(rig.shared));
        }
        const after = try snapshotDirectory(a, rig.legacy);
        defer freeSnapshot(a, after);
        try expectSameSnapshot(kept, after);

        const marker = try std.fmt.allocPrint(a, "{s}/" ++ DELETED_MARKERS_DIR ++ "/{s}", .{ rig.shared_root, rig.sid.asSlice() });
        defer a.free(marker);
        const record = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, marker, a, .limited(MAX_DELETION_MARKER_BYTES));
        defer a.free(record);
        const parsed = try std.json.parseFromSlice(DeletionRecord, a, record, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(rig.sid.asSlice(), parsed.value.session_id);
        try std.testing.expect(parsed.value.deleted_at_ms > 0);
    }
}

test "a delete that was cut off after its marker leaves the session in sight, and the next delete finishes it" {
    const a = std.testing.allocator;
    const T = TwoCopies;
    var rig: T = undefined;
    try rig.init(.{ T.first, T.plain }, .{ T.first, T.plain });
    defer rig.deinit();
    const shared: StateRoot = .{ .path = rig.shared_root };
    var marker: DeletionMarker = .init(a, rig.shared_root, rig.sid);
    try marker.write();
    const listed = try listSessionsMerged(T.cwd, shared, .{ .path = rig.legacy_root }, a);
    defer freeSessionList(listed, a);
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try rig.expectDeleted();
    try std.testing.expectError(error.NotFound, deleteSessionEverywhere(a, shared, .{ .path = rig.legacy_root }, T.cwd, rig.sid));
}

test "a delete that is refused or fails leaves no marker, and one whose marker cannot be written deletes nothing" {
    const a = std.testing.allocator;
    const T = TwoCopies;
    var rig: T = undefined;
    try rig.init(.{ T.first, T.plain }, .{ T.first, T.plain });
    defer rig.deinit();
    const shared: StateRoot = .{ .path = rig.shared_root };
    var step: []const u8 = "the session is open";
    errdefer std.debug.print("failed at: {s}\n", .{step});
    {
        var held = try session_lock.SessionLock.acquire(rig.shared);
        defer held.release();
        try std.testing.expectError(error.SessionOpen, deleteSessionEverywhere(a, shared, null, T.cwd, rig.sid));
        try std.testing.expect(!isSessionDeleted(rig.shared_root, rig.sid.asSlice()));
    }
    const Occupier = struct {
        var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        var path_len: usize = 0;

        fn occupy(_: []const u8, tombstone: [:0]const u8) void {
            var file_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
            const file = std.fmt.bufPrintZ(&file_buf, "{s}/occupied", .{tombstone}) catch return;
            util_fs.mkdirParents(tombstone) catch return;
            const fd = pfs.open(file.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
            if (fd >= 0) pfs.close(fd);
            @memcpy(path_buf[0..tombstone.len], tombstone);
            path_len = tombstone.len;
        }
    };
    step = "the rename is refused";
    testing_hooks.before_rename = Occupier.occupy;
    defer testing_hooks.before_rename = null;
    try std.testing.expectError(error.DeleteFailed, deleteSessionEverywhere(a, shared, null, T.cwd, rig.sid));
    try util_fs.removeTreeNoFollow(a, Occupier.path_buf[0..Occupier.path_len], .{});
    try rig.expectRefused(error.DeleteFailed);
    try util_fs.removeTreeNoFollow(a, Occupier.path_buf[0..Occupier.path_len], .{});
    testing_hooks.before_rename = null;
    try std.testing.expect(!isSessionDeleted(rig.shared_root, rig.sid.asSlice()));

    step = "there is no room for the marker";
    testing_hooks.marker_room = .nothing;
    defer testing_hooks.marker_room = .record;
    try std.testing.expectError(error.NoSpace, deleteSessionEverywhere(a, shared, null, T.cwd, rig.sid));
    try rig.expectRefused(error.NoSpace);
    try std.testing.expect(hasTranscriptFile(rig.shared) and !isSessionDeleted(rig.shared_root, rig.sid.asSlice()));
    testing_hooks.marker_room = .record;

    step = "a file is put where the markers go";
    const in_the_way = try std.fmt.allocPrintSentinel(a, "{s}/" ++ DELETED_MARKERS_DIR, .{rig.shared_root}, 0);
    defer a.free(in_the_way);
    try std.Io.Dir.cwd().deleteTree(std.testing.io, in_the_way);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = in_the_way, .data = "" });
    step = "a file is where the markers go";
    try std.testing.expectError(error.DeleteFailed, deleteSessionEverywhere(a, shared, null, T.cwd, rig.sid));
    step = "a file is where the markers go, the callers are refused";
    try rig.expectRefused(error.DeleteFailed);
    try std.testing.expect(hasTranscriptFile(rig.shared));
    step = "the way is clear again";
    try std.Io.Dir.cwd().deleteFile(std.testing.io, in_the_way);
    try rig.expectDeleted();
}

test "only a marker this format writes, or the empty one an earlier build wrote, hides a session" {
    const id = "0123456789abcdef01234567";
    try std.testing.expect(namesDeletion("", id));
    try std.testing.expect(namesDeletion("{\"schema_version\":\"metacodes.deleted_session.v1\",\"session_id\":\"" ++ id ++ "\",\"deleted_at_ms\":5,\"later\":1}", id));
    for ([_][]const u8{
        "x",
        "{}",
        "{\"schema_version\":\"metacodes.deleted_session.v2\",\"session_id\":\"" ++ id ++ "\",\"deleted_at_ms\":5}",
        "{\"schema_version\":\"metacodes.deleted_session.v1\",\"session_id\":\"ffffffffffffffffffffffff\",\"deleted_at_ms\":5}",
        " " ** MAX_DELETION_MARKER_BYTES,
    }) |bytes| try std.testing.expect(!namesDeletion(bytes, id));
}

test "a deleted session that could not be started over stays deleted" {
    const a = std.testing.allocator;
    const T = TwoCopies;
    var rig: T = undefined;
    try rig.init(.{ T.first, T.plain }, .{ T.first, T.plain });
    defer rig.deinit();
    const shared: StateRoot = .{ .path = rig.shared_root };
    var outcome = try deleteSessionEverywhere(a, shared, null, T.cwd, rig.sid);
    defer outcome.deinit(a);
    const in_the_way = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ rig.shared, session_lock.FILE_NAME }, 0);
    defer a.free(in_the_way);
    try util_fs.mkdirParents(in_the_way);
    if (Writer.init(a, T.cwd, shared, "m", rig.sid)) |opened| {
        var writer = opened;
        writer.deinit();
        return error.OpenedWithoutALock;
    } else |_| {}
    try std.testing.expect(isSessionDeleted(rig.shared_root, rig.sid.asSlice()));
    const listed = try listSessionsMerged(T.cwd, shared, .{ .path = rig.legacy_root }, a);
    defer freeSessionList(listed, a);
    try std.testing.expectEqual(@as(usize, 0), listed.len);
    try std.testing.expectEqual(@as(c_int, 0), pfs.rmdir(in_the_way.ptr));
    {
        var writer = try Writer.init(a, T.cwd, shared, "m", rig.sid);
        defer writer.deinit();
        try std.testing.expect(isSessionDeleted(rig.shared_root, rig.sid.asSlice()));
    }
    try std.testing.expect(isSessionDeleted(rig.shared_root, rig.sid.asSlice()));
    const still_listed = try listSessionsMerged(T.cwd, shared, .{ .path = rig.legacy_root }, a);
    defer freeSessionList(still_listed, a);
    try std.testing.expectEqual(@as(usize, 0), still_listed.len);

    var writer = try Writer.init(a, T.cwd, shared, "m", rig.sid);
    defer writer.deinit();
    var conv = Conversation.init(a);
    defer conv.deinit();
    try std.testing.expectEqual(FlushOutcome.written, writer.flushWithOutcome(&conv));
    try std.testing.expect(isSessionDeleted(rig.shared_root, rig.sid.asSlice()));
    try conv.appendText(.user, "started over");
    try std.testing.expectEqual(FlushOutcome.written, writer.flushWithOutcome(&conv));
    try std.testing.expect(!isSessionDeleted(rig.shared_root, rig.sid.asSlice()));
}

test "a deleted session whose first flush fails stays deleted until a flush writes" {
    const a = std.testing.allocator;
    const T = TwoCopies;
    var rig: T = undefined;
    try rig.init(.{ T.first, T.plain }, .{ T.first, T.plain });
    defer rig.deinit();
    const shared: StateRoot = .{ .path = rig.shared_root };
    var outcome = try deleteSessionEverywhere(a, shared, null, T.cwd, rig.sid);
    defer outcome.deinit(a);
    var writer = try Writer.init(a, T.cwd, shared, "m", rig.sid);
    defer writer.deinit();
    var conv = Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "new conversation");

    const blocking_transcript = try std.fmt.allocPrintSentinel(a, "{s}/transcript.jsonl", .{rig.shared}, 0);
    defer a.free(blocking_transcript);
    try util_fs.mkdirParents(blocking_transcript);
    try std.testing.expect(writer.flushWithOutcome(&conv) != .written);
    try std.testing.expect(isSessionDeleted(rig.shared_root, rig.sid.asSlice()));
    try std.testing.expectEqual(@as(c_int, 0), pfs.rmdir(blocking_transcript.ptr));
    try std.testing.expectEqual(FlushOutcome.written, writer.flushWithOutcome(&conv));
    try std.testing.expect(!isSessionDeleted(rig.shared_root, rig.sid.asSlice()));
}

test "a deleted session whose marker cannot be removed refuses its first flush without writing a transcript" {
    if (@import("builtin").os.tag == .windows or std.c.geteuid() == 0) return error.SkipZigTest;
    const a = std.testing.allocator;
    const T = TwoCopies;
    var rig: T = undefined;
    try rig.init(.{ T.first, T.plain }, .{ T.first, T.plain });
    defer rig.deinit();
    const shared: StateRoot = .{ .path = rig.shared_root };
    var outcome = try deleteSessionEverywhere(a, shared, null, T.cwd, rig.sid);
    defer outcome.deinit(a);
    const markers = try std.fmt.allocPrintSentinel(a, "{s}/" ++ DELETED_MARKERS_DIR, .{rig.shared_root}, 0);
    defer a.free(markers);
    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(markers.ptr, 0o500));
    defer _ = pfs.chmod(markers.ptr, 0o700);
    var writer = try Writer.init(a, T.cwd, shared, "m", rig.sid);
    defer writer.deinit();
    var conv = Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "blocked");
    try std.testing.expectEqual(FlushOutcome{ .failed = .io_error }, writer.flushWithOutcome(&conv));
    try std.testing.expect(isSessionDeleted(rig.shared_root, rig.sid.asSlice()));
    try std.testing.expect(!hasTranscriptFile(rig.shared));
}

test "a full disk does not keep a session from being deleted: an empty marker says the same, and hides the original in another place" {
    const a = std.testing.allocator;
    const T = TwoCopies;
    var rig: T = undefined;
    try rig.init(.{ T.first, T.plain }, .{ T.first, T.plain });
    defer rig.deinit();
    testing_hooks.marker_room = .empty_file;
    defer testing_hooks.marker_room = .record;
    var outcome = try deleteSessionEverywhere(a, .{ .path = rig.shared_root }, null, T.cwd, rig.sid);
    defer outcome.deinit(a);
    const marker = try std.fmt.allocPrintSentinel(a, "{s}/" ++ DELETED_MARKERS_DIR ++ "/{s}", .{ rig.shared_root, rig.sid.asSlice() }, 0);
    defer a.free(marker);
    try std.testing.expectEqual(@as(u64, 0), (try pfs.statNoFollow(marker.ptr)).size);
    try std.testing.expect(isSessionDeleted(rig.shared_root, rig.sid.asSlice()));
    try std.testing.expect(!hasTranscriptFile(rig.shared) and hasTranscriptFile(rig.legacy));
    const listed = try listSessionsMerged(T.cwd, .{ .path = rig.shared_root }, .{ .path = rig.legacy_root }, a);
    defer freeSessionList(listed, a);
    try std.testing.expectEqual(@as(usize, 0), listed.len);
}

test "a marker that cannot be read is written again before anything is deleted, and nothing is deleted when it cannot be" {
    if (@import("builtin").os.tag == .windows or std.c.geteuid() == 0) return error.SkipZigTest;
    const a = std.testing.allocator;
    const T = TwoCopies;
    var rig: T = undefined;
    try rig.init(.{ T.first, T.plain }, .{ T.first, T.plain });
    defer rig.deinit();
    const markers = try std.fmt.allocPrintSentinel(a, "{s}/" ++ DELETED_MARKERS_DIR, .{rig.shared_root}, 0);
    defer a.free(markers);
    const marker = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ markers, rig.sid.asSlice() }, 0);
    defer a.free(marker);
    try util_fs.mkdirParents(markers);
    try writeTestFile(a, markers, rig.sid.asSlice(), "not a marker");
    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(marker.ptr, 0));
    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(markers.ptr, 0o500));
    {
        defer _ = pfs.chmod(markers.ptr, 0o700);
        try std.testing.expectError(error.DeleteFailed, deleteSessionEverywhere(a, .{ .path = rig.shared_root }, null, T.cwd, rig.sid));
        try std.testing.expect(hasTranscriptFile(rig.shared));
    }
    var outcome = try deleteSessionEverywhere(a, .{ .path = rig.shared_root }, null, T.cwd, rig.sid);
    defer outcome.deinit(a);
    try std.testing.expect(!hasTranscriptFile(rig.shared));
    try std.testing.expect(recordedDeletion(rig.shared_root, rig.sid.asSlice()) == .named);
}

test "a delete by content id keeps an old copy it may read but not remove, and hides it" {
    if (@import("builtin").os.tag == .windows or std.c.geteuid() == 0) return error.SkipZigTest;
    const a = std.testing.allocator;
    const T = TwoCopies;
    for ([_][]const u8{ T.first, T.first ++ T.third }, [_]bool{ true, false }) |legacy, deletes| {
        var rig: T = undefined;
        try rig.init(.{ T.first ++ T.second, T.plain }, .{ legacy, T.plain });
        defer rig.deinit();
        const legacy_z = try a.dupeZ(u8, rig.legacy);
        defer a.free(legacy_z);
        try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(legacy_z.ptr, 0o500));
        defer _ = pfs.chmod(legacy_z.ptr, 0o700);
        if (!deletes) {
            try rig.expectRefused(error.ContentChanged);
            continue;
        }
        var found: ContentId = .none;
        var outcome = try rig.delete(&found);
        defer outcome.deinit(a);
        try std.testing.expectEqualStrings(rig.legacy, outcome.legacy_retained.?);
        try std.testing.expect(!hasTranscriptFile(rig.shared));
        try std.testing.expect(hasTranscriptFile(rig.legacy));
        try std.testing.expect(isSessionDeleted(rig.shared_root, rig.sid.asSlice()));
    }
}

test "deleteSession removes a deeply nested session whole and leaves no tombstone" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const root: StateRoot = .{ .path = root_buf[0..root_len] };

    const sid = genSessionId();
    const dir = try testSavedSession(a, root, sid);
    defer a.free(dir);
    var deep = std.ArrayList(u8).empty;
    defer deep.deinit(a);
    try deep.appendSlice(a, dir);
    for (0..12) |_| try deep.appendSlice(a, "/d");
    try util_fs.mkdirParents(deep.items);
    try deep.appendSlice(a, "/leaf\x00");
    const fd = pfs.open(@ptrCast(deep.items.ptr), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
    try std.testing.expect(fd >= 0);
    pfs.close(fd);

    try deleteSession(a, root, "/dummy/cwd", sid);
    try testExpectDirEntries(a, std.fs.path.dirname(dir).?, &.{FOLDER_META_NAME});
}

test "deleteSession whose removal fails reports the session deleted, never lists it again, and the next delete removes what it left" {
    if (@import("builtin").os.tag == .windows or std.c.geteuid() == 0) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const root: StateRoot = .{ .path = root_buf[0..root_len] };

    const sid = genSessionId();
    const dir = try testSavedSession(a, root, sid);
    defer a.free(dir);
    const project = std.fs.path.dirname(dir).?;
    const pinned = try std.fmt.allocPrintSentinel(a, "{s}/pinned", .{dir}, 0);
    defer a.free(pinned);
    try util_fs.mkdirParents(pinned);
    const pinned_file = try std.fmt.allocPrintSentinel(a, "{s}/file", .{pinned}, 0);
    defer a.free(pinned_file);
    const fd = pfs.open(pinned_file.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
    try std.testing.expect(fd >= 0);
    pfs.close(fd);
    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(pinned.ptr, 0o500));

    try deleteSession(a, root, "/dummy/cwd", sid);
    const dir_z = try a.dupeZ(u8, dir);
    defer a.free(dir_z);
    try std.testing.expect(!pfs.exists(dir_z.ptr));
    const listed = try listSessions("/dummy/cwd", root, a);
    defer freeSessionList(listed, a);
    try std.testing.expectEqual(@as(usize, 0), listed.len);
    try std.testing.expectError(error.NotFound, deleteSession(a, root, "/dummy/cwd", sid));

    var left = try testDirEntries(a, project);
    defer testFreeDirEntries(a, &left);
    try std.testing.expectEqual(@as(usize, 2), left.items.len);
    try std.testing.expect(isTombstoneName(left.items[0]));
    try std.testing.expectEqualStrings(FOLDER_META_NAME, left.items[1]);
    const left_pinned = try std.fmt.allocPrintSentinel(a, "{s}/{s}/pinned", .{ project, left.items[0] }, 0);
    defer a.free(left_pinned);
    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(left_pinned.ptr, 0o700));

    const next = genSessionId();
    const next_dir = try testSavedSession(a, root, next);
    defer a.free(next_dir);
    try deleteSession(a, root, "/dummy/cwd", next);
    try testExpectDirEntries(a, project, &.{FOLDER_META_NAME});
}

test "deleteSession removes saved session and refuses missing or symlink" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const root: StateRoot = .{ .path = root_buf[0..root_len] };

    const sid = genSessionId();
    {
        var writer = try Writer.init(a, "/dummy/cwd", root, "m", sid);
        defer writer.deinit();
        var conv = Conversation.init(a);
        defer conv.deinit();
        try conv.appendText(.user, "delete me");
        try std.testing.expectEqual(FlushOutcome.written, writer.flushWithOutcome(&conv));
        try std.testing.expectEqual(Writer.FD_UNSET, writer.fd);
    }

    const before = try listSessions("/dummy/cwd", root, a);
    defer freeSessionList(before, a);
    try std.testing.expectEqual(@as(usize, 1), before.len);

    try deleteSession(a, root, "/dummy/cwd", sid);
    const after = try listSessions("/dummy/cwd", root, a);
    defer freeSessionList(after, a);
    try std.testing.expectEqual(@as(usize, 0), after.len);
    try std.testing.expectError(error.NotFound, deleteSession(a, root, "/dummy/cwd", sid));

    if (@import("builtin").os.tag != .windows) {
        const line = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"kept\"}]}\n";
        for ([_][]const u8{ "outside", "outside-with-a-session" }, [_]bool{ false, true }) |name, holds_session| {
            errdefer std.debug.print("link to {s}\n", .{name});
            const outside = try std.fs.path.join(a, &.{ root.path, name });
            defer a.free(outside);
            try util_fs.mkdirParents(outside);
            if (holds_session) try writeTestFile(a, outside, "transcript.jsonl", line);
            const link_id = genSessionId();
            const link_dir = try sessionDir(a, root, "/dummy/cwd", link_id);
            defer a.free(link_dir);
            try std.Io.Dir.cwd().symLink(std.testing.io, outside, link_dir, .{ .is_directory = true });
            try std.testing.expectError(error.NotDirectory, deleteSession(a, root, "/dummy/cwd", link_id));
            for ([_]ContentId{ .none, content_id.Transcript.of(line).with(0, null) }) |wanted| {
                var found: ContentId = .none;
                try std.testing.expectError(error.NotDirectory, deleteSessionIfUnchanged(a, root, null, "/dummy/cwd", link_id, .{ .id = wanted, .found = &found }));
            }
            const outside_z = try a.dupeZ(u8, outside);
            defer a.free(outside_z);
            try std.testing.expect(pfs.exists(outside_z.ptr));
            const link_z = try a.dupeZ(u8, link_dir);
            defer a.free(link_z);
            try std.testing.expectEqual(pfs.PathStat.Kind.symlink, (try pfs.statNoFollow(link_z.ptr)).kind);
            try std.testing.expect(!isSessionDeleted(root.path, link_id.asSlice()));
            if (holds_session) {
                const kept = try readFileForTest(a, outside, "transcript.jsonl");
                defer a.free(kept);
                try std.testing.expectEqualStrings(line, kept);
            }
        }
    }
}

const FileSnapshot = struct {
    name: []u8,
    bytes: []u8,
    inode: u64,
    modified_wall_ns: i128,
};

fn snapshotDirectory(a: std.mem.Allocator, dir: []const u8) ![]FileSnapshot {
    const dir_z = try a.dupeZ(u8, dir);
    defer a.free(dir_z);
    var files: std.ArrayList(FileSnapshot) = .empty;
    errdefer {
        for (files.items) |file| {
            a.free(file.name);
            a.free(file.bytes);
        }
        files.deinit(a);
    }
    var it = pdir.open(dir_z.ptr) orelse return error.OpenFailed;
    defer pdir.close(&it);
    while (pdir.next(&it)) |entry| {
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        const path = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir, entry.name }, 0);
        defer a.free(path);
        const fd = pfs.open(path.ptr, .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
        if (fd < 0) return error.OpenFailed;
        defer _ = pfs.close(fd);
        const info = try pfs.fileInfo(fd);
        var bytes: std.ArrayList(u8) = .empty;
        errdefer bytes.deinit(a);
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = try readChunk(fd, &buf);
            if (n == 0) break;
            try bytes.appendSlice(a, buf[0..n]);
        }
        const name = try a.dupe(u8, entry.name);
        errdefer a.free(name);
        const owned = try bytes.toOwnedSlice(a);
        errdefer a.free(owned);
        try files.append(a, .{ .name = name, .bytes = owned, .inode = info.inode, .modified_wall_ns = info.modified_wall_ns });
    }
    const out = try files.toOwnedSlice(a);
    std.sort.heap(FileSnapshot, out, {}, struct {
        fn lt(_: void, x: FileSnapshot, y: FileSnapshot) bool {
            return std.mem.lessThan(u8, x.name, y.name);
        }
    }.lt);
    return out;
}

fn freeSnapshot(a: std.mem.Allocator, files: []FileSnapshot) void {
    for (files) |file| {
        a.free(file.name);
        a.free(file.bytes);
    }
    a.free(files);
}

fn expectSameSnapshot(expected: []const FileSnapshot, actual: []const FileSnapshot) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |x, y| {
        try std.testing.expectEqualStrings(x.name, y.name);
        try std.testing.expectEqualStrings(x.bytes, y.bytes);
        try std.testing.expectEqual(x.inode, y.inode);
        try std.testing.expectEqual(x.modified_wall_ns, y.modified_wall_ns);
    }
}

fn writeTestFile(a: std.mem.Allocator, dir: []const u8, name: []const u8, bytes: []const u8) !void {
    const path = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir, name }, 0);
    defer a.free(path);
    try writeDurableFile(path, bytes);
}

fn inspectUnchanged(a: std.mem.Allocator, claim: *const Claim) !Inspected {
    const before = try snapshotDirectory(a, claim.dir);
    defer freeSnapshot(a, before);
    var inspected = try claim.inspect(a);
    errdefer inspected.deinit(a);
    const after = try snapshotDirectory(a, claim.dir);
    defer freeSnapshot(a, after);
    try expectSameSnapshot(before, after);
    return inspected;
}

test "Claim.inspect reads the transcript and meta.json and writes nothing, whatever it finds" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const dir = try sessionDir(a, .{ .path = root_buf[0..root_len] }, "/dummy/cwd", genSessionId());
    defer a.free(dir);
    var claim = try Claim.acquire(a, dir);
    defer claim.release();

    var absent = try inspectUnchanged(a, &claim);
    defer absent.deinit(a);
    try std.testing.expect(absent == .absent);

    var conv = Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "hello");
    try conv.appendText(.assistant, "hi there");
    try claim.writeInitial("m", &conv);

    var complete = try inspectUnchanged(a, &claim);
    defer complete.deinit(a);
    try std.testing.expect(complete.present.complete);
    try std.testing.expectEqual(@as(usize, 2), complete.present.conversation.len());
    try std.testing.expectEqualStrings("hi there", complete.present.conversation.messages.items[1].blocks[0].text);
    try std.testing.expect(complete.present.meta.?.eql(metaFields("m", &conv)));

    var rendered: std.Io.Writer.Allocating = .init(a);
    defer rendered.deinit();
    for (conv.messages.items) |*m| {
        try Writer.renderMessageJson(&rendered.writer, m);
        try rendered.writer.writeByte('\n');
    }
    try rendered.writer.writeAll("{\"role\":\"user\",\"blo");
    try writeTestFile(a, dir, "transcript.jsonl", rendered.written());
    var tail = try inspectUnchanged(a, &claim);
    defer tail.deinit(a);
    try std.testing.expect(!tail.present.complete);
    try std.testing.expectEqual(@as(usize, 2), tail.present.conversation.len());

    try writeTestFile(a, dir, "transcript.jsonl", "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"bad \xff byte\"}]}\n");
    const before_damaged = try snapshotDirectory(a, dir);
    defer freeSnapshot(a, before_damaged);
    try std.testing.expectError(error.UnparsableRecord, claim.inspect(a));
    const after_damaged = try snapshotDirectory(a, dir);
    defer freeSnapshot(a, after_damaged);
    try expectSameSnapshot(before_damaged, after_damaged);

    try writeTestFile(a, dir, "transcript.jsonl", rendered.written()[0 .. rendered.written().len - "{\"role\":\"user\",\"blo".len]);
    for ([_][]const u8{ "{\"model\":\"m\",\"message_count\":2,\"title_gu", "{\"model\":\"m\",\"format_vers" }) |ambiguous_meta| {
        try writeTestFile(a, dir, "meta.json", ambiguous_meta);
        const before_ambiguous = try snapshotDirectory(a, dir);
        defer freeSnapshot(a, before_ambiguous);
        try std.testing.expectError(error.InvalidMeta, claim.inspect(a));
        const after_ambiguous = try snapshotDirectory(a, dir);
        defer freeSnapshot(a, after_ambiguous);
        try expectSameSnapshot(before_ambiguous, after_ambiguous);
    }

    try writeTestFile(a, dir, "meta.json", "{\"format_version\":1,\"model\":\"m\",\"message_count\":2,\"title_gu");
    var damaged_meta = try inspectUnchanged(a, &claim);
    defer damaged_meta.deinit(a);
    try std.testing.expect(damaged_meta.present.complete);
    try std.testing.expect(damaged_meta.present.meta == null);

    try writeTestFile(a, dir, "meta.json", "{\"model\":\"m\",\"last_modified_ns\":1,\"message_count\":2,\"title_guess\":\"hello\",\"compact_boundary\":0}");
    var partial_meta = try inspectUnchanged(a, &claim);
    defer partial_meta.deinit(a);
    try std.testing.expect(partial_meta.present.meta == null);

    const meta_path = try std.fmt.allocPrintSentinel(a, "{s}/meta.json", .{dir}, 0);
    defer a.free(meta_path);
    try pfs.unlinkPath(meta_path.ptr);
    var missing_meta = try inspectUnchanged(a, &claim);
    defer missing_meta.deinit(a);
    try std.testing.expect(missing_meta.present.complete);
    try std.testing.expect(missing_meta.present.meta == null);
}

test "metaFields is what writeMeta renders, apart from last_modified_ns" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    var writer = try Writer.init(a, "/dummy/cwd", .{ .path = root_buf[0..root_len] }, "model-a", genSessionId());
    defer writer.deinit();
    var conv = Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.assistant, "before any user text");
    try conv.appendText(.user, "the \"first\" user line\nwith a break");
    try conv.appendText(.assistant, "reply");
    try conv.restoreCompactState(1, "summary \"quoted\"");
    try std.testing.expectEqual(FlushOutcome.written, writer.flushWithOutcome(&conv));

    var claim = try Claim.acquire(a, writer.dir);
    defer claim.release();
    var inspected = try claim.inspect(a);
    defer inspected.deinit(a);
    const expected = metaFields("model-a", &conv);
    try std.testing.expect(inspected.present.meta.?.eql(expected));
    try std.testing.expectEqual(@as(usize, 3), expected.message_count);
    try std.testing.expectEqual(@as(usize, 1), expected.compact_boundary);

    var rendered: std.Io.Writer.Allocating = .init(a);
    defer rendered.deinit();
    try renderMeta(&rendered.writer, expected, 0, DEFAULT_WRITER_PRODUCT, KERNEL_VERSION, .{}, null);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, rendered.written(), .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 13), parsed.value.object.count());
}

test "Claim.acquire while another holder has the transcript lock is LockBusy" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const dir = try sessionDir(a, .{ .path = root_buf[0..root_len] }, "/dummy/cwd", genSessionId());
    defer a.free(dir);
    var held = try Claim.acquire(a, dir);
    try std.testing.expectError(error.LockBusy, Claim.acquireWith(a, dir, .{ .retries = 2, .min_backoff_ms = 1, .max_backoff_ms = 2 }));
    held.release();
    var next = try Claim.acquireWith(a, dir, .{ .retries = 2, .min_backoff_ms = 1, .max_backoff_ms = 2 });
    next.release();
}

test "UTF-8 repair rejects post-repair line and file size overflow in import and resume" {
    const a = std.testing.allocator;
    const prefix = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"";
    const suffix = "\"}]}\n";

    const buildLine = struct {
        fn make(alloc: std.mem.Allocator, total_with_nl: usize, invalid_byte: bool) ![]u8 {
            const buf = try alloc.alloc(u8, total_with_nl);
            const payload_len = total_with_nl - prefix.len - suffix.len;
            @memcpy(buf[0..prefix.len], prefix);
            @memset(buf[prefix.len .. prefix.len + payload_len], 'a');
            if (invalid_byte) buf[prefix.len + payload_len - 1] = 0x80;
            @memcpy(buf[prefix.len + payload_len ..], suffix);
            return buf;
        }
    }.make;

    {
        const line_over = try buildLine(a, MAX_TRANSCRIPT_LINE_BYTES + 1, true);
        defer a.free(line_over);
        try std.testing.expectError(error.TranscriptTooLarge, prepareTranscriptImport(line_over, a));
    }

    const line_over = try buildLine(a, MAX_TRANSCRIPT_LINE_BYTES, true);
    defer a.free(line_over);
    try std.testing.expectError(error.TranscriptLineTooLarge, prepareTranscriptImport(line_over, a));

    {
        const line_fit = try buildLine(a, MAX_TRANSCRIPT_LINE_BYTES - 2, true);
        defer a.free(line_fit);
        const prepared_fit = try prepareTranscriptImport(line_fit, a);
        defer if (prepared_fit.repaired_bytes) |b| a.free(b);
        try std.testing.expectEqual(@as(usize, 1), prepared_fit.message_count);
        try std.testing.expectEqual(MAX_TRANSCRIPT_LINE_BYTES, prepared_fit.repaired_bytes.?.len);
    }

    const chunk_len: usize = 15 * 1024 * 1024;
    const clean_chunk = try buildLine(a, chunk_len, false);
    defer a.free(clean_chunk);
    const tail_chunk = try buildLine(a, MAX_TRANSCRIPT_BYTES - 8 * chunk_len, true);
    defer a.free(tail_chunk);

    const total_last_over = try a.alloc(u8, MAX_TRANSCRIPT_BYTES);
    defer a.free(total_last_over);
    for (0..8) |i| @memcpy(total_last_over[i * chunk_len .. (i + 1) * chunk_len], clean_chunk);
    @memcpy(total_last_over[8 * chunk_len ..], tail_chunk);
    try std.testing.expectError(error.TranscriptTooLarge, prepareTranscriptImport(total_last_over, a));

    const total_first_over = try a.alloc(u8, MAX_TRANSCRIPT_BYTES);
    defer a.free(total_first_over);
    @memcpy(total_first_over[0..tail_chunk.len], tail_chunk);
    for (0..8) |i| @memcpy(total_first_over[tail_chunk.len + i * chunk_len .. tail_chunk.len + (i + 1) * chunk_len], clean_chunk);
    try std.testing.expectError(error.TranscriptTooLarge, prepareTranscriptImport(total_first_over, a));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const dir = try sessionDir(a, .{ .path = root_buf[0..root_len] }, "/dummy/cwd", genSessionId());
    defer a.free(dir);
    try util_fs.mkdirParents(dir);
    try writeTestFile(a, dir, "meta.json", "{\"format_version\":1,\"writer_product\":\"metacodes\",\"kernel_version\":\"0.1.0\",\"model\":\"m\",\"last_modified_ns\":1,\"message_count\":1,\"title_guess\":\"a\",\"compact_boundary\":0,\"compact_summary\":null}\n");
    try writeTestFile(a, dir, "transcript.jsonl", line_over);

    var held = try session_lock.SessionLock.acquire(dir);
    defer held.release();
    var conv = Conversation.init(a);
    defer conv.deinit();
    try std.testing.expectError(error.TranscriptLineTooLarge, loadTranscriptForResume(&conv, dir, a, &held));
    try std.testing.expectEqual(@as(usize, 0), conv.len());
    const after = try snapshotDirectory(a, dir);
    defer freeSnapshot(a, after);
    var saw_transcript = false;
    for (after) |file| {
        try std.testing.expect(std.mem.indexOf(u8, file.name, ".corrupt") == null);
        if (std.mem.eql(u8, file.name, "transcript.jsonl")) {
            try std.testing.expectEqualStrings(line_over, file.bytes);
            saw_transcript = true;
        }
    }
    try std.testing.expect(saw_transcript);
}

test "canonicalSessionCwd resolves symlinks and rejects relative, NUL, or missing paths" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "real-project");
    var base_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &base_buf);
    const base = base_buf[0..base_len];
    const real = try std.fs.path.join(a, &.{ base, "real-project" });
    defer a.free(real);
    try @import("metacodes-base").platform.test_support.symlinkOrSkip(tmp.dir, std.testing.io, real, "link-project", .{ .is_directory = true });
    const link = try std.fs.path.join(a, &.{ base, "link-project" });
    defer a.free(link);

    const canon_real = try canonicalSessionCwd(a, real);
    defer a.free(canon_real);
    const canon_link = try canonicalSessionCwd(a, link);
    defer a.free(canon_link);
    try std.testing.expectEqualStrings(canon_real, canon_link);
    try std.testing.expectEqualSlices(u8, &hashCwd(canon_real), &hashCwd(canon_link));

    try std.testing.expectError(error.InvalidCwd, canonicalSessionCwd(a, ""));
    try std.testing.expectError(error.InvalidCwd, canonicalSessionCwd(a, "relative/path"));
    try std.testing.expectError(error.InvalidCwd, canonicalSessionCwd(a, "/tmp/\x00bad"));
    const missing = try std.fs.path.join(a, &.{ base, "does-not-exist" });
    defer a.free(missing);
    try std.testing.expectError(error.InvalidCwd, canonicalSessionCwd(a, missing));
}

test "normalizeCanonicalSessionCwd handles Windows verbatim, separators, drive case, and POSIX paths" {
    const a = std.testing.allocator;
    const win_drive = try normalizeCanonicalSessionCwd(a, "\\\\?\\c:\\Users\\dev\\repo\\", true);
    defer a.free(win_drive);
    try std.testing.expectEqualStrings("C:/Users/dev/repo", win_drive);

    const win_plain = try normalizeCanonicalSessionCwd(a, "C:/Users/dev/repo", true);
    defer a.free(win_plain);
    try std.testing.expectEqualStrings("C:/Users/dev/repo", win_plain);
    try std.testing.expectEqualSlices(u8, &hashCwd(win_drive), &hashCwd(win_plain));

    const win_root = try normalizeCanonicalSessionCwd(a, "\\\\?\\d:\\", true);
    defer a.free(win_root);
    try std.testing.expectEqualStrings("D:/", win_root);

    const win_unc = try normalizeCanonicalSessionCwd(a, "\\\\?\\UNC\\srv\\share\\proj\\", true);
    defer a.free(win_unc);
    try std.testing.expectEqualStrings("//srv/share/proj", win_unc);

    try std.testing.expectError(
        error.InvalidCwd,
        normalizeCanonicalSessionCwd(a, "\\\\?\\Volume{0b3d8a4e-0000-0000-0000-100000000000}\\proj", true),
    );
    try std.testing.expectError(error.InvalidCwd, normalizeCanonicalSessionCwd(a, "", true));

    const posix_path = try normalizeCanonicalSessionCwd(a, "/var/tmp/repo/", false);
    defer a.free(posix_path);
    try std.testing.expectEqualStrings("/var/tmp/repo", posix_path);

    const posix_root = try normalizeCanonicalSessionCwd(a, "/", false);
    defer a.free(posix_root);
    try std.testing.expectEqualStrings("/", posix_root);
}

test "meta.json persists creator_product, auto_title, custom_title, created_at_ms, archived, byte_size, and extras across flushes and mutations" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const root: StateRoot = .{ .path = root_buf[0..root_len] };
    const sid = genSessionId();

    var conv = Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "first message title guess");

    var first_created_ms: i64 = 0;
    {
        var writer = try Writer.init(a, "/project/a", root, "model-1", sid);
        defer writer.deinit();
        writer.setWriterProduct("metawork");
        try std.testing.expectEqual(FlushOutcome.written, writer.flushWithOutcome(&conv));

        const raw_initial = try readMetaForTest(a, writer.dir);
        defer a.free(raw_initial);
        try std.testing.expect(std.mem.indexOf(u8, raw_initial, "\"auto_title\"") == null);
        try std.testing.expect(std.mem.indexOf(u8, raw_initial, "\"creator_product\":\"metawork\"") != null);

        try std.testing.expect(try writer.writeAutoTitle("auto generated title"));
        const raw_auto = try readMetaForTest(a, writer.dir);
        defer a.free(raw_auto);
        try std.testing.expect(std.mem.indexOf(u8, raw_auto, "\"auto_title\":\"auto generated title\"") != null);

        try writer.rename("user renamed title");
        try std.testing.expect(!(try writer.writeAutoTitle("late auto title")));
        try writer.setArchived(true);

        const meta_active = try readSessionMeta(writer.dir, a);
        defer meta_active.deinit(a);
        try std.testing.expectEqualStrings("metawork", meta_active.creator_product);
        try std.testing.expectEqualStrings("auto generated title", meta_active.auto_title);
        try std.testing.expectEqualStrings("user renamed title", meta_active.custom_title);
        try std.testing.expect(meta_active.archived);
        try std.testing.expect(meta_active.created_at_ms > 0);
        try std.testing.expect(meta_active.byte_size > 0);
        first_created_ms = meta_active.created_at_ms;

        try std.testing.expectError(error.SessionOpen, renameSession(a, root, "/project/a", sid, "blocked"));
        try std.testing.expectError(error.SessionOpen, setArchived(a, root, "/project/a", sid, false));
    }

    const dir = try sessionDir(a, root, "/project/a", sid);
    defer a.free(dir);
    {
        const before_raw = try readMetaForTest(a, dir);
        defer a.free(before_raw);
        const trimmed = std.mem.trimEnd(u8, before_raw, "\r\n ");
        const with_extra = try std.fmt.allocPrint(a, "{s},\"host_ext\":{{\"k\":42}}}}\n", .{trimmed[0 .. trimmed.len - 1]});
        defer a.free(with_extra);
        try writeTestFile(a, dir, "meta.json", with_extra);
    }

    try renameSession(a, root, "/project/a", sid, "");
    try setArchived(a, root, "/project/a", sid, false);

    {
        const listed = try listSessions("/project/a", root, a);
        defer freeSessionList(listed, a);
        try std.testing.expectEqual(@as(usize, 1), listed.len);
        try std.testing.expectEqualStrings("auto generated title", listed[0].title);
        try std.testing.expectEqualStrings("first message title guess", listed[0].title_guess);
        try std.testing.expectEqualStrings("auto generated title", listed[0].auto_title);
        try std.testing.expectEqualStrings("", listed[0].custom_title);
        try std.testing.expectEqualStrings("metawork", listed[0].creator_product);
        try std.testing.expectEqual(first_created_ms, listed[0].created_at_ms);
        try std.testing.expect(!listed[0].archived);
        try std.testing.expect(listed[0].byte_size > 0);
    }

    {
        try conv.appendText(.assistant, "reply");
        const dir_owned = try a.dupe(u8, dir);
        var writer = try Writer.openExisting(a, dir_owned, "model-1", 1);
        defer writer.deinit();
        writer.setWriterProduct("metacodes");
        try std.testing.expectEqual(FlushOutcome.written, writer.flushWithOutcome(&conv));
    }

    const after_flush = try readSessionMeta(dir, a);
    defer after_flush.deinit(a);
    try std.testing.expectEqualStrings("metacodes", after_flush.writer_product);
    try std.testing.expectEqualStrings("metawork", after_flush.creator_product);
    try std.testing.expectEqualStrings("auto generated title", after_flush.auto_title);
    try std.testing.expectEqualStrings("", after_flush.custom_title);
    try std.testing.expectEqual(first_created_ms, after_flush.created_at_ms);
    try std.testing.expect(!after_flush.archived);

    const after_raw = try readMetaForTest(a, dir);
    defer a.free(after_raw);
    try std.testing.expect(std.mem.indexOf(u8, after_raw, "\"host_ext\":{\"k\":42}") != null);
}

test "renameSession and setArchived validate inputs, honor legacy fallbacks, and fail closed on v2 format" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const root: StateRoot = .{ .path = root_buf[0..root_len] };

    const too_long = "a" ** (MAX_CUSTOM_TITLE_BYTES + 1);
    try std.testing.expectError(error.TitleTooLong, validateCustomTitle(too_long));
    try std.testing.expectError(error.InvalidCustomTitle, validateCustomTitle("bad\nline"));
    try std.testing.expectError(error.InvalidCustomTitle, validateCustomTitle("bad\x1b]0;pwn\x07"));
    try std.testing.expectError(error.InvalidCustomTitle, validateCustomTitle("bad\xe2\x80\xaetext"));
    try std.testing.expectError(error.InvalidCustomTitle, validateCustomTitle(&[_]u8{ 0xff, 0xfe }));
    try validateCustomTitle("");
    try validateCustomTitle("a" ** MAX_CUSTOM_TITLE_BYTES);

    const legacy_sid = SessionId.fromSlice("000001a287d8000000000001").?;
    const legacy_dir = try sessionDir(a, root, "/legacy/cwd", legacy_sid);
    defer a.free(legacy_dir);
    try util_fs.mkdirParents(legacy_dir);
    try writeTestFile(a, legacy_dir, "meta.json", "{\"format_version\":1,\"writer_product\":\"metawork\",\"model\":\"m\",\"last_modified_ns\":123456,\"message_count\":2,\"title_guess\":\"legacy title\",\"compact_boundary\":0,\"compact_summary\":null}\n");

    const legacy_meta = try readSessionMeta(legacy_dir, a);
    defer legacy_meta.deinit(a);
    try std.testing.expectEqualStrings("metawork", legacy_meta.creator_product);
    try std.testing.expectEqual(createdAtMsFromSessionId(legacy_sid.asSlice()).?, legacy_meta.created_at_ms);
    try std.testing.expect(!legacy_meta.archived);

    try renameSession(a, root, "/legacy/cwd", legacy_sid, "renamed legacy");
    const renamed_meta = try readSessionMeta(legacy_dir, a);
    defer renamed_meta.deinit(a);
    try std.testing.expectEqualStrings("renamed legacy", renamed_meta.custom_title);
    try std.testing.expectEqualStrings("legacy title", renamed_meta.title_guess);
    try std.testing.expectEqualStrings("metawork", renamed_meta.creator_product);
    try std.testing.expectEqual(@as(i128, 123456), renamed_meta.last_modified_ns);

    const v2_sid = genSessionId();
    const v2_dir = try sessionDir(a, root, "/legacy/cwd", v2_sid);
    defer a.free(v2_dir);
    try util_fs.mkdirParents(v2_dir);
    const v2_meta = "{\"format_version\":2,\"writer_product\":\"future\",\"model\":\"m\",\"last_modified_ns\":1,\"message_count\":1,\"title_guess\":\"v2\",\"compact_boundary\":0,\"compact_summary\":null}\n";
    try writeTestFile(a, v2_dir, "meta.json", v2_meta);

    try std.testing.expectError(error.UnsupportedTranscriptFormat, renameSession(a, root, "/legacy/cwd", v2_sid, "nope"));
    try std.testing.expectError(error.UnsupportedTranscriptFormat, setArchived(a, root, "/legacy/cwd", v2_sid, true));
    const v2_after = try readMetaForTest(a, v2_dir);
    defer a.free(v2_after);
    try std.testing.expectEqualStrings(v2_meta, v2_after);

    const lock_path = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ v2_dir, session_lock.FILE_NAME }, 0);
    defer a.free(lock_path);
    try std.testing.expect(!pfs.exists(lock_path.ptr));

    try std.testing.expectError(error.NotFound, renameSession(a, root, "/legacy/cwd", genSessionId(), "missing"));
}

test "validateCustomTitle rejects whitespace-only strings and Unicode line separators while allowing empty clear" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidCustomTitle, validateCustomTitle(" "));
    try std.testing.expectError(error.InvalidCustomTitle, validateCustomTitle("   "));
    try std.testing.expectError(error.InvalidCustomTitle, validateCustomTitle("\u{3000}\u{00a0}"));
    try std.testing.expectError(error.InvalidCustomTitle, validateCustomTitle("line\u{2028}sep"));
    try std.testing.expectError(error.InvalidCustomTitle, validateCustomTitle("para\u{2029}sep"));
    try validateCustomTitle("");
    try validateCustomTitle(" valid title ");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const root: StateRoot = .{ .path = root_buf[0..root_len] };
    const sid = genSessionId();

    {
        var conv = Conversation.init(a);
        defer conv.deinit();
        try conv.appendText(.user, "guess title");
        var writer = try Writer.init(a, "/ws/title", root, "m", sid);
        defer writer.deinit();
        try std.testing.expectEqual(FlushOutcome.written, writer.flushWithOutcome(&conv));
        try writer.rename("initial custom");
    }

    try std.testing.expectError(error.InvalidCustomTitle, renameSession(a, root, "/ws/title", sid, "   "));
    try std.testing.expectError(error.InvalidCustomTitle, renameSession(a, root, "/ws/title", sid, "a\u{2028}b"));
    try std.testing.expectError(error.InvalidCustomTitle, renameSession(a, root, "/ws/title", sid, "a\u{2029}b"));

    const dir = try sessionDir(a, root, "/ws/title", sid);
    defer a.free(dir);
    const unchanged = try readSessionMeta(dir, a);
    defer unchanged.deinit(a);
    try std.testing.expectEqualStrings("initial custom", unchanged.custom_title);

    try renameSession(a, root, "/ws/title", sid, "");
    const cleared = try readSessionMeta(dir, a);
    defer cleared.deinit(a);
    try std.testing.expectEqualStrings("", cleared.custom_title);
    try std.testing.expectEqualStrings("guess title", cleared.title_guess);
}

test "renameSession and setArchived reject non-regular meta.json symlink and directory" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const root: StateRoot = .{ .path = root_buf[0..root_len] };

    const dir_sid = genSessionId();
    const dir_sess = try sessionDir(a, root, "/ws/meta-kind", dir_sid);
    defer a.free(dir_sess);
    const meta_as_dir = try std.fs.path.join(a, &.{ dir_sess, "meta.json" });
    defer a.free(meta_as_dir);
    try util_fs.mkdirParents(meta_as_dir);

    try std.testing.expectError(error.InvalidMeta, renameSession(a, root, "/ws/meta-kind", dir_sid, "new"));
    try std.testing.expectError(error.InvalidMeta, setArchived(a, root, "/ws/meta-kind", dir_sid, true));
    const dir_lock = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir_sess, session_lock.FILE_NAME }, 0);
    defer a.free(dir_lock);
    try std.testing.expect(!pfs.exists(dir_lock.ptr));

    const outside_body = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":1,\"message_count\":1,\"title_guess\":\"outside\",\"compact_boundary\":0,\"compact_summary\":null}\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "outside.json", .data = outside_body });
    const outside_path = try std.fs.path.join(a, &.{ root.path, "outside.json" });
    defer a.free(outside_path);

    const link_sid = genSessionId();
    const link_sess = try sessionDir(a, root, "/ws/meta-kind", link_sid);
    defer a.free(link_sess);
    try util_fs.mkdirParents(link_sess);
    const rel_link_meta = try std.fmt.allocPrint(a, "projects/{s}/{s}/meta.json", .{ hashCwd("/ws/meta-kind")[0..], link_sid.asSlice() });
    defer a.free(rel_link_meta);
    try @import("metacodes-base").platform.test_support.symlinkOrSkip(tmp.dir, std.testing.io, outside_path, rel_link_meta, .{});

    try std.testing.expectError(error.InvalidMeta, renameSession(a, root, "/ws/meta-kind", link_sid, "hijack"));
    try std.testing.expectError(error.InvalidMeta, setArchived(a, root, "/ws/meta-kind", link_sid, true));
    const link_lock = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ link_sess, session_lock.FILE_NAME }, 0);
    defer a.free(link_lock);
    try std.testing.expect(!pfs.exists(link_lock.ptr));
    const outside_after = try readFileForTest(a, root.path, "outside.json");
    defer a.free(outside_after);
    try std.testing.expectEqualStrings(outside_body, outside_after);
}
test "firstUserPromptExcerpt and firstAssistantTextExcerpt handle long UTF-8, host/context filtering, and Skill JSON expansion" {
    const a = std.testing.allocator;
    var conv = Conversation.init(a);
    defer conv.deinit();

    try conv.appendHostText("host injected line");
    const reminder = try context_blocks.render(a, &.{.{ .label = "User context", .text = "ctx" }});
    defer a.free(reminder.?);
    try conv.appendUserParts(&.{
        .{ .text = reminder.? },
        .{ .image = .{ .media_type = "image/png", .data = "AAAA" } },
        .{ .text = "{\"type\":\"metask.skill-invocation/v1\",\"broken\":" },
        .{ .text = "{\"type\":\"metask.skill-invocation/v1\",\"invocation_name\":\"review\",\"arguments\":{\"values\":[\"pr\",\"1728\",\"with space\"]}}" },
    });
    const skill_ex = (try firstUserPromptExcerpt(a, conv.messages.items, 1_000)).?;
    defer a.free(skill_ex);
    try std.testing.expectEqualStrings("/review pr 1728 \"with space\"", skill_ex);
    try std.testing.expect(std.mem.indexOf(u8, skill_ex, "metask.skill-invocation") == null);

    var conv_long = Conversation.init(a);
    defer conv_long.deinit();
    var long_zh = std.ArrayList(u8).empty;
    defer long_zh.deinit(a);
    for (0..500) |_| try long_zh.appendSlice(a, "测");
    try conv_long.appendText(.user, long_zh.items);
    const zh_ex = (try firstUserPromptExcerpt(a, conv_long.messages.items, 1_000)).?;
    defer a.free(zh_ex);
    try std.testing.expect(zh_ex.len > TITLE_MAX_BYTES);
    try std.testing.expect(zh_ex.len <= 1_000);
    try std.testing.expect(std.unicode.utf8ValidateSlice(zh_ex));

    var blocks = try a.alloc(msg_mod.Block, 3);
    blocks[0] = .{ .thinking = try a.dupe(u8, "hidden chain of thought") };
    blocks[1] = .{ .reasoning_item = .{ .model = try a.dupe(u8, "m"), .json = try a.dupe(u8, "{}") } };
    blocks[2] = .{ .text = try a.dupe(u8, "Visible assistant answer") };
    try conv_long.messages.append(a, .{ .role = .assistant, .blocks = blocks });
    const asst_ex = (try firstAssistantTextExcerpt(a, conv_long.messages.items, 400)).?;
    defer a.free(asst_ex);
    try std.testing.expectEqualStrings("Visible assistant answer", asst_ex);
}

test "canonical CWD writes and legacy-hash fallback read/list/rename/archive/delete for symlinked POSIX dirs and Windows-style paths" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const sessions_path = try std.fmt.allocPrint(a, "{s}/sessions", .{base});
    defer a.free(sessions_path);
    const root: StateRoot = .{ .path = sessions_path };

    const win_hashes = try sessionCwdHashesForStyle(a, "c:\\Users\\dev\\repo\\", "C:\\Users\\dev\\repo", true);
    const win_canon = hashCwd("C:/Users/dev/repo");
    try std.testing.expectEqualSlices(u8, &win_canon, &win_hashes.canonical);
    try std.testing.expect(win_hashes.legacySlice().len >= 1);
    var saw_raw_win = false;
    for (win_hashes.legacySlice()) |lh| {
        if (std.mem.eql(u8, &lh, &hashCwd("c:\\Users\\dev\\repo\\"))) saw_raw_win = true;
    }
    try std.testing.expect(saw_raw_win);

    if (@import("builtin").os.tag == .windows) return;

    const real_dir = try std.fmt.allocPrint(a, "{s}/real-work", .{base});
    defer a.free(real_dir);
    try util_fs.mkdirParents(real_dir);
    const link_dir = try std.fmt.allocPrint(a, "{s}/link-work", .{base});
    defer a.free(link_dir);
    try tmp.dir.symLink(std.testing.io, real_dir, "link-work", .{ .is_directory = true });

    const legacy_hash = hashCwd(link_dir);
    const canon_hash = try sessionCwdHash(a, link_dir);
    try std.testing.expect(!std.mem.eql(u8, &legacy_hash, &canon_hash));

    const legacy_sid = genSessionId();
    const legacy_dir = try sessionDirForHash(a, root, legacy_hash[0..], legacy_sid);
    defer a.free(legacy_dir);
    try util_fs.mkdirParents(legacy_dir);
    try writeTestFile(a, legacy_dir, "meta.json", "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":100,\"message_count\":1,\"title_guess\":\"from legacy hash\",\"compact_boundary\":0,\"compact_summary\":null}\n");
    try writeTestFile(a, legacy_dir, "transcript.jsonl", "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"from legacy hash\"}]}\n");

    const canon_sid = genSessionId();
    {
        var w = try Writer.init(a, link_dir, root, "m", canon_sid);
        defer w.deinit();
        var conv = Conversation.init(a);
        defer conv.deinit();
        try conv.appendText(.user, "new canonical write");
        w.flush(&conv);
        try std.testing.expect(std.mem.indexOf(u8, w.dir, canon_hash[0..]) != null);
    }

    const listed = try listSessions(link_dir, root, a);
    defer freeSessionList(listed, a);
    try std.testing.expectEqual(@as(usize, 2), listed.len);

    const resolved_legacy = (try resolveExistingSessionDir(a, root, link_dir, legacy_sid)).?;
    defer a.free(resolved_legacy);
    try std.testing.expectEqualStrings(legacy_dir, resolved_legacy);

    try renameSession(a, root, link_dir, legacy_sid, "renamed via symlink");
    try setArchived(a, root, link_dir, legacy_sid, true);
    const updated_meta = try readSessionMeta(legacy_dir, a);
    defer updated_meta.deinit(a);
    try std.testing.expectEqualStrings("renamed via symlink", updated_meta.custom_title);
    try std.testing.expect(updated_meta.archived);

    const dup_canon_dir = try sessionDirForHash(a, root, canon_hash[0..], legacy_sid);
    defer a.free(dup_canon_dir);
    try util_fs.mkdirParents(dup_canon_dir);
    try writeTestFile(a, dup_canon_dir, "meta.json", "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":200,\"message_count\":2,\"title_guess\":\"canonical wins\",\"compact_boundary\":0,\"compact_summary\":null}\n");

    const listed_dup = try listSessions(link_dir, root, a);
    defer freeSessionList(listed_dup, a);
    try std.testing.expectEqual(@as(usize, 2), listed_dup.len);
    for (listed_dup) |entry| {
        if (std.mem.eql(u8, entry.id, legacy_sid.asSlice())) {
            try std.testing.expectEqualStrings("canonical wins", entry.title);
        }
    }

    try deleteSession(a, root, link_dir, legacy_sid);
    const dup_canon_z = try a.dupeZ(u8, dup_canon_dir);
    defer a.free(dup_canon_z);
    const legacy_dir_z = try a.dupeZ(u8, legacy_dir);
    defer a.free(legacy_dir_z);
    try std.testing.expect(!pfs.exists(dup_canon_z.ptr));
    try std.testing.expect(!pfs.exists(legacy_dir_z.ptr));
    try std.testing.expectError(error.NotFound, deleteSession(a, root, link_dir, legacy_sid));
    try std.testing.expect((try resolveExistingSessionDir(a, root, link_dir, legacy_sid)) == null);
}

test "S7: expandSkillInvocationExcerpt handles arbitrary JSON key order and rejects duplicates" {
    const a = std.testing.allocator;

    var conv_reordered = Conversation.init(a);
    defer conv_reordered.deinit();
    try conv_reordered.appendText(
        .user,
        "{\"type\":\"metask.skill-invocation/v1\",\"arguments\":{\"extra\":true,\"values\":[\"pr\",\"1733\",\"needs quote\"]},\"invocation_name\":\"review\"}",
    );
    const expanded = (try firstUserPromptExcerpt(a, conv_reordered.messages.items, 1_000)).?;
    defer a.free(expanded);
    try std.testing.expectEqualStrings("/review pr 1733 \"needs quote\"", expanded);

    var conv_dup = Conversation.init(a);
    defer conv_dup.deinit();
    try conv_dup.appendText(
        .user,
        "{\"type\":\"metask.skill-invocation/v1\",\"arguments\":{\"values\":[\"a\"]},\"arguments\":{\"values\":[\"b\"]},\"invocation_name\":\"review\"}",
    );
    try std.testing.expect((try firstUserPromptExcerpt(a, conv_dup.messages.items, 1_000)) == null);

    var conv_no_name = Conversation.init(a);
    defer conv_no_name.deinit();
    try conv_no_name.appendText(
        .user,
        "{\"type\":\"metask.skill-invocation/v1\",\"arguments\":{\"values\":[\"a\"]}}",
    );
    try std.testing.expect((try firstUserPromptExcerpt(a, conv_no_name.messages.items, 1_000)) == null);
}

const ContentRig = struct {
    tmp: std.testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8,
    writer: Writer,
    conversation: Conversation,

    fn init(self: *ContentRig) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        const root_len = try self.tmp.dir.realPath(std.testing.io, &self.root_buf);
        self.writer = try Writer.init(std.testing.allocator, "/dummy/cwd", .{ .path = self.root_buf[0..root_len] }, "m", genSessionId());
        self.conversation = Conversation.init(std.testing.allocator);
    }

    fn deinit(self: *ContentRig) void {
        self.conversation.deinit();
        self.writer.deinit();
        self.tmp.cleanup();
    }

    fn flush(self: *ContentRig) !ContentId {
        try std.testing.expectEqual(FlushOutcome.written, self.writer.flushWithOutcome(&self.conversation));
        const written = self.writer.contentId().?;
        try std.testing.expect(written.eql(try self.onDisk()));
        return written;
    }

    fn onDisk(self: *ContentRig) !ContentId {
        var seen = Conversation.init(std.testing.allocator);
        defer seen.deinit();
        return viewTranscript(&seen, self.writer.dir, std.testing.allocator);
    }

    fn append(self: *ContentRig, name: []const u8, bytes: []const u8) !void {
        const path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/{s}", .{ self.writer.dir, name }, 0);
        defer std.testing.allocator.free(path);
        const fd = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .APPEND = true }, 0);
        try std.testing.expect(fd >= 0);
        defer pfs.close(fd);
        try std.testing.expect(pfs.writeAll(fd, bytes));
    }
};

test "the content id a writer keeps is the one a reader computes, and only changes to the conversation change it" {
    var rig: ContentRig = undefined;
    try rig.init();
    defer rig.deinit();
    try std.testing.expect(rig.writer.contentId().?.eql(.none));
    try rig.conversation.appendText(.user, "first");
    const first = try rig.flush();
    try rig.conversation.appendText(.assistant, "second");
    try rig.conversation.appendText(.user, "third");
    const third = try rig.flush();
    try std.testing.expect(!third.eql(first));

    try rig.writer.rename("another title");
    try rig.writer.setArchived(true);
    try std.testing.expect(third.eql(try rig.onDisk()));
    try std.testing.expect(third.eql(try rig.flush()));

    try rig.conversation.restoreCompactState(1, "what came before");
    const compacted = try rig.flush();
    try std.testing.expect(!compacted.eql(third));

    rig.writer.rewriteOnNextFlush();
    try std.testing.expect(compacted.eql(try rig.flush()));
    try rig.append("transcript.jsonl", "{\"role\":\"assist");
    try std.testing.expect(compacted.eql(try rig.onDisk()));
}

test "repairs noted while opening leave the files alone, and doing them later equals doing them at once" {
    var rig: ContentRig = undefined;
    try rig.init();
    defer rig.deinit();
    const a = std.testing.allocator;
    try rig.conversation.appendText(.user, "first");
    const before = try rig.flush();
    try rig.append("transcript.jsonl", "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"bad \xe4 byte\"}]}\n{\"role\":\"us");
    const damaged = try rig.onDisk();
    try std.testing.expect(!damaged.eql(before));
    const files = try snapshotDirectory(a, rig.writer.dir);
    defer freeSnapshot(a, files);

    var opened = Conversation.init(a);
    defer opened.deinit();
    const noted = try openTranscript(&opened, rig.writer.dir, a, &rig.writer.session_lock, .deferred);
    try std.testing.expect(noted.needs_repair);
    try std.testing.expect(noted.as_found.content.eql(damaged));
    try std.testing.expectEqual(@as(usize, 2), opened.len());
    const untouched = try snapshotDirectory(a, rig.writer.dir);
    defer freeSnapshot(a, untouched);
    try expectSameSnapshot(files, untouched);

    const repaired = try repairTranscript(rig.writer.dir, a, &rig.writer.session_lock);
    try std.testing.expect(!repaired.content.eql(damaged));
    try std.testing.expect(repaired.content.eql(try rig.onDisk()));
    var again = Conversation.init(a);
    defer again.deinit();
    const settled = try openTranscript(&again, rig.writer.dir, a, &rig.writer.session_lock, .deferred);
    try std.testing.expect(!settled.needs_repair);
    try std.testing.expect(settled.as_found.content.eql(repaired.content));

    rig.writer.follow(settled.saved);
    rig.writer.resetForResumed("m", again.len());
    try again.appendText(.assistant, "after the repair");
    try std.testing.expectEqual(FlushOutcome.written, rig.writer.flushWithOutcome(&again));
    try std.testing.expect(rig.writer.contentId().?.eql(try rig.onDisk()));
}

const LeftLock = struct {
    rig: ContentRig,
    fake: file_lock.for_tests.FakeClock,

    const Way = *const fn (self: *LeftLock) anyerror!void;

    fn waitOf(self: *LeftLock, way: Way) !i64 {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const left_ms = @divTrunc(util_time.nowWallNs(), std.time.ns_per_ms);
        try file_lock.for_tests.leaveLock(try std.fmt.bufPrint(&buf, "{s}/transcript.jsonl", .{self.rig.writer.dir}), left_ms, .pid_and_time);
        self.fake = .{ .wall_ms = left_ms + 100 };
        file_lock.for_tests.clock = self.fake.interface();
        defer file_lock.for_tests.clock = null;
        try way(self);
        return self.fake.waited_ms;
    }

    fn opensClaim(self: *LeftLock) !void {
        var claim = try Claim.acquireToOpen(std.testing.allocator, self.rig.writer.dir);
        defer claim.release();
        var inspected = try claim.inspect(std.testing.allocator);
        defer inspected.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 1), inspected.present.conversation.len());
    }

    fn opens(self: *LeftLock, repairs: Repairs) !void {
        var seen = Conversation.init(std.testing.allocator);
        defer seen.deinit();
        _ = try openTranscript(&seen, self.rig.writer.dir, std.testing.allocator, &self.rig.writer.session_lock, repairs);
        try std.testing.expectEqual(@as(usize, 1), seen.len());
    }

    fn opensAndRepairs(self: *LeftLock) !void {
        return self.opens(.now);
    }

    fn opensBeforeRepairs(self: *LeftLock) !void {
        return self.opens(.deferred);
    }

    fn resumes(self: *LeftLock) !void {
        var seen = Conversation.init(std.testing.allocator);
        defer seen.deinit();
        try loadTranscriptForResume(&seen, self.rig.writer.dir, std.testing.allocator, &self.rig.writer.session_lock);
        try std.testing.expectEqual(@as(usize, 1), seen.len());
    }

    fn opensUnsaved(self: *LeftLock) !void {
        var seen = Conversation.init(std.testing.allocator);
        defer seen.deinit();
        try loadTranscriptToOpen(&seen, self.rig.writer.dir, std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 1), seen.len());
    }

    fn catchesUp(self: *LeftLock) !void {
        var claim = try Claim.acquire(std.testing.allocator, self.rig.writer.dir);
        claim.release();
    }

    fn repairsLater(self: *LeftLock) !void {
        _ = try repairTranscript(self.rig.writer.dir, std.testing.allocator, &self.rig.writer.session_lock);
    }

    fn loads(self: *LeftLock) !void {
        var seen = Conversation.init(std.testing.allocator);
        defer seen.deinit();
        try loadTranscript(&seen, self.rig.writer.dir, std.testing.allocator);
    }

    fn views(self: *LeftLock) !void {
        try std.testing.expect(self.rig.writer.contentId().?.eql(try self.rig.onDisk()));
    }

    fn saves(self: *LeftLock) !void {
        try self.rig.conversation.appendText(.assistant, "not saved");
        const outcome = self.rig.writer.flushWithOutcome(&self.rig.conversation);
        if (outcome == .failed and outcome.failed == .lock_busy) return error.LockBusy;
    }

    fn savesDuringRun(self: *LeftLock) !void {
        if (self.rig.writer.flushDuringRun(&self.rig.conversation, RunSaves.LOCK_WAIT_MS) == .lock_busy) return error.LockBusy;
    }

    fn renames(self: *LeftLock) !void {
        try self.rig.writer.rename("another title");
    }

    fn deletes(self: *LeftLock) !void {
        self.rig.writer.session_lock.release();
        try deleteSessionDir(std.testing.allocator, self.rig.writer.dir, SessionId.fromSlice(std.fs.path.basename(self.rig.writer.dir)).?);
    }
};

test "opening a session in every way and viewing it outlast a lock left 0.1 s before, and nothing else waits longer than it did" {
    var left: LeftLock = undefined;
    try left.rig.init();
    defer left.rig.deinit();
    try left.rig.conversation.appendText(.user, "first");
    _ = try left.rig.flush();
    inline for (.{ "opensClaim", "opensAndRepairs", "opensBeforeRepairs", "resumes", "opensUnsaved", "views" }) |name| {
        errdefer std.debug.print("{s}: waited {d} ms\n", .{ name, left.fake.waited_ms });
        const waited = try left.waitOf(@field(LeftLock, name));
        try std.testing.expect(waited > 9_900 and waited <= 10_100);
    }
    inline for (.{ "catchesUp", "repairsLater", "loads", "saves", "renames", "deletes" }) |name| {
        errdefer std.debug.print("{s}: waited {d} ms\n", .{ name, left.fake.waited_ms });
        try std.testing.expectError(error.LockBusy, left.waitOf(@field(LeftLock, name)));
        try std.testing.expectEqual(@as(i64, 9_655), left.fake.waited_ms);
    }
    try std.testing.expectError(error.LockBusy, left.waitOf(LeftLock.savesDuringRun));
    try std.testing.expect(left.fake.waited_ms <= RunSaves.LOCK_WAIT_MS);
}

test "a delete that names the version it means removes only that version, wherever the session is kept" {
    var rig: ContentRig = undefined;
    try rig.init();
    defer rig.deinit();
    const a = std.testing.allocator;
    try rig.conversation.appendText(.user, "first");
    const first = try rig.flush();
    const root: StateRoot = .{ .path = std.fs.path.dirname(std.fs.path.dirname(std.fs.path.dirname(rig.writer.dir).?).?).? };
    const id = SessionId.fromSlice(std.fs.path.basename(rig.writer.dir)).?;
    var found: ContentId = .none;
    try std.testing.expectError(error.SessionOpen, deleteSessionIfUnchanged(a, root, null, "/dummy/cwd", id, .{ .id = first, .found = &found }));
    try rig.conversation.appendText(.assistant, "written after it was looked at");
    const second = try rig.flush();
    rig.writer.session_lock.release();
    try std.testing.expectError(error.ContentChanged, deleteSessionIfUnchanged(a, root, null, "/dummy/cwd", id, .{ .id = first, .found = &found }));
    try std.testing.expect(found.eql(second));
    try std.testing.expect(second.eql(try rig.onDisk()));
    try std.testing.expectError(error.ContentChanged, deleteSessionIfUnchanged(a, root, null, "/dummy/cwd", id, .{ .id = .none, .found = &found }));
    const unwritable = try std.fmt.allocPrint(a, "{s}/transcript.jsonl/sessions", .{rig.writer.dir});
    defer a.free(unwritable);
    try std.testing.expectError(error.DeleteFailed, deleteSessionIfUnchanged(a, .{ .path = unwritable }, root, "/dummy/cwd", id, .{ .id = second, .found = &found }));
    try std.testing.expect(second.eql(try rig.onDisk()));
    const shared = try std.fmt.allocPrint(a, "{s}/shared", .{root.path});
    defer a.free(shared);
    const elsewhere: StateRoot = .{ .path = shared };
    var outcome = try deleteSessionIfUnchanged(a, elsewhere, root, "/dummy/cwd", id, .{ .id = second, .found = &found });
    defer outcome.deinit(a);
    try std.testing.expect(outcome.legacy_retained == null);
    try std.testing.expect(!hasTranscriptFile(rig.writer.dir));
    try std.testing.expect(isSessionDeleted(shared, id.asSlice()));
}

test "skillInvocationTitle accepts arbitrary JSON key order and rejects duplicates or missing name (#1795)" {
    var buf: TitleBuffer = undefined;
    const reordered = "{\"type\":\"metask.skill-invocation/v1\",\"arguments\":{\"extra\":1,\"values\":[\"pr\",\"1795\",\"needs quote\"]},\"invocation_name\":\"review\"}";
    try std.testing.expectEqualStrings("/review pr 1795 \"needs quote\"", skillInvocationTitle(reordered, &buf).?);
    const ordered = "{\"type\":\"metask.skill-invocation/v1\",\"invocation_name\":\"review\",\"arguments\":{\"values\":[\"pr\"]}}";
    try std.testing.expectEqualStrings("/review pr", skillInvocationTitle(ordered, &buf).?);
    const dup_args = "{\"type\":\"metask.skill-invocation/v1\",\"arguments\":{\"values\":[\"a\"]},\"arguments\":{\"values\":[\"b\"]},\"invocation_name\":\"review\"}";
    try std.testing.expect(skillInvocationTitle(dup_args, &buf) == null);
    const dup_name = "{\"type\":\"metask.skill-invocation/v1\",\"invocation_name\":\"a\",\"invocation_name\":\"b\"}";
    try std.testing.expect(skillInvocationTitle(dup_name, &buf) == null);
    const missing_name = "{\"type\":\"metask.skill-invocation/v1\",\"arguments\":{\"values\":[\"a\"]}}";
    try std.testing.expect(skillInvocationTitle(missing_name, &buf) == null);
}

test "folder.json is recorded on save, backfilled only for existing project dirs, and ignored by listSessions" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(io, &root_buf)];

    const state_path = try std.fmt.allocPrint(a, "{s}/sessions", .{base});
    defer a.free(state_path);
    const work_a = try std.fmt.allocPrint(a, "{s}/proj-a", .{base});
    defer a.free(work_a);
    const work_b = try std.fmt.allocPrint(a, "{s}/proj-b", .{base});
    defer a.free(work_b);
    const work_c = try std.fmt.allocPrint(a, "{s}/proj-c", .{base});
    defer a.free(work_c);
    try util_fs.mkdirParents(state_path);
    try util_fs.mkdirParents(work_a);
    try util_fs.mkdirParents(work_b);
    try util_fs.mkdirParents(work_c);
    const state_root: StateRoot = .{ .path = state_path };

    ensureFolderRecord(a, state_root, work_c);
    const proj_c = try projectDir(a, state_root, work_c);
    defer a.free(proj_c);
    const proj_c_z = try a.dupeZ(u8, proj_c);
    defer a.free(proj_c_z);
    try std.testing.expect(!pfs.exists(proj_c_z.ptr));

    const sid_a = genSessionId();
    var writer = try Writer.init(a, work_a, state_root, "test-model", sid_a);
    defer writer.deinit();
    var conv = Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "hello from proj a");
    try std.testing.expectEqual(FlushOutcome.written, writer.flushWithOutcome(&conv));

    const proj_a = try projectDir(a, state_root, work_a);
    defer a.free(proj_a);
    const hash_a = try sessionCwdHash(a, work_a);
    const canon_a = try canonicalSessionCwd(a, work_a);
    defer a.free(canon_a);
    const recorded_a = (try readVerifiedFolderPath(a, proj_a, hash_a[0..])).?;
    defer a.free(recorded_a);
    try std.testing.expectEqualStrings(canon_a, recorded_a);

    const listed = try listSessions(work_a, state_root, a);
    defer freeSessionList(listed, a);
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try std.testing.expectEqualStrings(sid_a.asSlice(), listed[0].id);

    const proj_b = try projectDir(a, state_root, work_b);
    defer a.free(proj_b);
    try util_fs.mkdirParents(proj_b);
    ensureFolderRecord(a, state_root, work_b);
    const hash_b = try sessionCwdHash(a, work_b);
    const canon_b = try canonicalSessionCwd(a, work_b);
    defer a.free(canon_b);
    const recorded_b = (try readVerifiedFolderPath(a, proj_b, hash_b[0..])).?;
    defer a.free(recorded_b);
    try std.testing.expectEqualStrings(canon_b, recorded_b);
}

test "folder.json rejects corrupted, mismatched, wrong-schema, relative, and symlinked files without breaking saves" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(io, &root_buf)];

    const state_path = try std.fmt.allocPrint(a, "{s}/sessions", .{base});
    defer a.free(state_path);
    const work = try std.fmt.allocPrint(a, "{s}/real-work", .{base});
    defer a.free(work);
    const other = try std.fmt.allocPrint(a, "{s}/other-work", .{base});
    defer a.free(other);
    try util_fs.mkdirParents(work);
    try util_fs.mkdirParents(other);
    const state_root: StateRoot = .{ .path = state_path };

    const proj = try projectDir(a, state_root, work);
    defer a.free(proj);
    const dir_hash = try sessionCwdHash(a, work);
    try util_fs.mkdirParents(proj);

    const bad_cases = [_][]const u8{
        "{not json",
        "[]",
        "{\"schema_version\":\"wrong.v1\",\"path\":\"/tmp/x\"}",
        "{\"schema_version\":\"metacodes.project_folder.v1\",\"path\":\"relative/path\"}",
        "{\"schema_version\":\"metacodes.project_folder.v1\",\"path\":\"\"}",
    };
    for (bad_cases) |body| {
        try writeTestFile(a, proj, FOLDER_META_NAME, body);
        try std.testing.expect((try readVerifiedFolderPath(a, proj, dir_hash[0..])) == null);
    }

    const tampered = try std.json.Stringify.valueAlloc(a, .{
        .schema_version = FOLDER_META_SCHEMA,
        .path = other,
    }, .{});
    defer a.free(tampered);
    try writeTestFile(a, proj, FOLDER_META_NAME, tampered);
    try std.testing.expect((try readVerifiedFolderPath(a, proj, dir_hash[0..])) == null);

    if (@import("builtin").os.tag != .windows) {
        const folder_file = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ proj, FOLDER_META_NAME }, 0);
        defer a.free(folder_file);
        pfs.unlinkPath(folder_file.ptr) catch {};
        const decoy = try std.fmt.allocPrint(a, "{s}/decoy.json", .{base});
        defer a.free(decoy);
        const valid_for_work = try std.json.Stringify.valueAlloc(a, .{
            .schema_version = FOLDER_META_SCHEMA,
            .path = work,
        }, .{});
        defer a.free(valid_for_work);
        try writeTestFile(a, base, "decoy.json", valid_for_work);
        const rel_link = try std.fmt.allocPrint(a, "sessions/projects/{s}/{s}", .{ dir_hash[0..], FOLDER_META_NAME });
        defer a.free(rel_link);
        try tmp.dir.symLink(io, decoy, rel_link, .{});
        try std.testing.expect((try readVerifiedFolderPath(a, proj, dir_hash[0..])) == null);
        pfs.unlinkPath(folder_file.ptr) catch {};
    }

    if (@import("builtin").os.tag != .windows and ppaths.uid() != 0) {
        const sid = genSessionId();
        var writer = try Writer.init(a, work, state_root, "test-model", sid);
        defer writer.deinit();
        const folder_file = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ proj, FOLDER_META_NAME }, 0);
        defer a.free(folder_file);
        pfs.unlinkPath(folder_file.ptr) catch {};

        const proj_z = try a.dupeZ(u8, proj);
        defer a.free(proj_z);
        _ = pfs.chmod(proj_z.ptr, 0o500);
        defer _ = pfs.chmod(proj_z.ptr, 0o700);

        ensureFolderRecord(a, state_root, work);
        var conv = Conversation.init(a);
        defer conv.deinit();
        try conv.appendText(.user, "save still succeeds");
        try std.testing.expectEqual(FlushOutcome.written, writer.flushWithOutcome(&conv));
        try std.testing.expect(!pfs.exists(folder_file.ptr));
    }
}

test "verifyFolderPathMatchesHash matches Windows drive letter case and slash variants consistently" {
    const a = std.testing.allocator;
    const h_canon = (try sessionCwdHashesForStyle(a, "C:\\Users\\Dev\\Project", null, true)).canonical;
    try std.testing.expect(try verifyFolderPathMatchesHash(a, "C:\\Users\\Dev\\Project", h_canon[0..]));
    try std.testing.expect(try verifyFolderPathMatchesHash(a, "c:\\Users\\Dev\\Project", h_canon[0..]));
    try std.testing.expect(try verifyFolderPathMatchesHash(a, "C:/Users/Dev/Project", h_canon[0..]));
    try std.testing.expect(try verifyFolderPathMatchesHash(a, "c:/Users/Dev/Project/", h_canon[0..]));
    try std.testing.expect(!try verifyFolderPathMatchesHash(a, "D:\\Users\\Dev\\Project", h_canon[0..]));
    try std.testing.expect(!try verifyFolderPathMatchesHash(a, "C:\\Users\\Dev\\Other", h_canon[0..]));
}

test "listSessionsAllFolders lists across folders with deleted, archived, dual-root, modified_after_ms, and unreadable folder rules" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(io, &root_buf)];

    const shared_path = try std.fmt.allocPrint(a, "{s}/shared", .{base});
    defer a.free(shared_path);
    const legacy_path = try std.fmt.allocPrint(a, "{s}/legacy", .{base});
    defer a.free(legacy_path);
    const work_a = try std.fmt.allocPrint(a, "{s}/folder-a", .{base});
    defer a.free(work_a);
    const work_b = try std.fmt.allocPrint(a, "{s}/folder-b", .{base});
    defer a.free(work_b);
    const work_deleted = try std.fmt.allocPrint(a, "{s}/folder-deleted", .{base});
    defer a.free(work_deleted);
    try util_fs.mkdirParents(shared_path);
    try util_fs.mkdirParents(legacy_path);
    try util_fs.mkdirParents(work_a);
    try util_fs.mkdirParents(work_b);
    try util_fs.mkdirParents(work_deleted);
    const shared_root: StateRoot = .{ .path = shared_path };
    const legacy_root: StateRoot = .{ .path = legacy_path };

    const sid_a = genSessionId();
    {
        var w = try Writer.init(a, work_a, shared_root, "m-a", sid_a);
        defer w.deinit();
        var c = Conversation.init(a);
        defer c.deinit();
        try c.appendText(.user, "session in a");
        try std.testing.expectEqual(FlushOutcome.written, w.flushWithOutcome(&c));
    }

    const sid_b = genSessionId();
    {
        var w = try Writer.init(a, work_b, shared_root, "m-b", sid_b);
        defer w.deinit();
        var c = Conversation.init(a);
        defer c.deinit();
        try c.appendText(.user, "session in b");
        try std.testing.expectEqual(FlushOutcome.written, w.flushWithOutcome(&c));
    }

    const sid_b_del = genSessionId();
    {
        var w = try Writer.init(a, work_b, shared_root, "m-del", sid_b_del);
        defer w.deinit();
        var c = Conversation.init(a);
        defer c.deinit();
        try c.appendText(.user, "deleted in b");
        try std.testing.expectEqual(FlushOutcome.written, w.flushWithOutcome(&c));
    }
    {
        var w_leg = try Writer.init(a, work_b, legacy_root, "m-del-leg", sid_b_del);
        defer w_leg.deinit();
        var c = Conversation.init(a);
        defer c.deinit();
        try c.appendText(.user, "deleted legacy copy");
        try std.testing.expectEqual(FlushOutcome.written, w_leg.flushWithOutcome(&c));
    }
    var del_outcome = try deleteSessionEverywhere(a, shared_root, legacy_root, work_b, sid_b_del);
    del_outcome.deinit(a);

    const sid_gone = genSessionId();
    const canon_deleted = try canonicalSessionCwd(a, work_deleted);
    defer a.free(canon_deleted);
    {
        var w = try Writer.init(a, work_deleted, shared_root, "m-gone", sid_gone);
        defer w.deinit();
        var c = Conversation.init(a);
        defer c.deinit();
        try c.appendText(.user, "from removed folder");
        try std.testing.expectEqual(FlushOutcome.written, w.flushWithOutcome(&c));
    }
    const work_deleted_z = try a.dupeZ(u8, work_deleted);
    defer a.free(work_deleted_z);
    _ = pfs.rmdir(work_deleted_z.ptr);

    const sid_unknown = genSessionId();
    const unknown_dir = try std.fmt.allocPrint(a, "{s}/projects/0123456789abcdef/{s}", .{ shared_path, sid_unknown.asSlice() });
    defer a.free(unknown_dir);
    try util_fs.mkdirParents(unknown_dir);
    try writeTestFile(a, unknown_dir, "meta.json", "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m-u\",\"last_modified_ns\":1000,\"message_count\":1,\"title_guess\":\"mystery\",\"compact_boundary\":0,\"compact_summary\":null}\n");
    try writeTestFile(a, unknown_dir, "transcript.jsonl", "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"mystery\"}]}\n");

    const sid_legacy_only = genSessionId();
    {
        var w = try Writer.init(a, work_b, legacy_root, "m-leg", sid_legacy_only);
        defer w.deinit();
        var c = Conversation.init(a);
        defer c.deinit();
        try c.appendText(.user, "legacy only in b");
        try std.testing.expectEqual(FlushOutcome.written, w.flushWithOutcome(&c));
    }

    const res = try listSessionsAllFolders(work_a, shared_root, legacy_root, .{}, a);
    defer res.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), res.unreadable_folders);
    try std.testing.expectEqual(@as(usize, 5), res.sessions.len);

    const canon_a = try canonicalSessionCwd(a, work_a);
    defer a.free(canon_a);
    const canon_b = try canonicalSessionCwd(a, work_b);
    defer a.free(canon_b);

    var saw_a = false;
    var saw_b = false;
    var saw_gone = false;
    var saw_unknown = false;
    var saw_legacy = false;
    for (res.sessions) |entry| {
        try std.testing.expect(!std.mem.eql(u8, entry.id, sid_b_del.asSlice()));
        if (std.mem.eql(u8, entry.id, sid_a.asSlice())) {
            saw_a = true;
            try std.testing.expect(entry.in_current_folder);
            try std.testing.expectEqual(FolderSource.recorded, entry.folder_source);
            try std.testing.expectEqualStrings(canon_a, entry.folder.?);
        } else if (std.mem.eql(u8, entry.id, sid_b.asSlice())) {
            saw_b = true;
            try std.testing.expect(!entry.in_current_folder);
            try std.testing.expectEqual(FolderSource.recorded, entry.folder_source);
            try std.testing.expectEqualStrings(canon_b, entry.folder.?);
        } else if (std.mem.eql(u8, entry.id, sid_gone.asSlice())) {
            saw_gone = true;
            try std.testing.expect(!entry.in_current_folder);
            try std.testing.expectEqual(FolderSource.recorded, entry.folder_source);
            try std.testing.expectEqualStrings(canon_deleted, entry.folder.?);
        } else if (std.mem.eql(u8, entry.id, sid_unknown.asSlice())) {
            saw_unknown = true;
            try std.testing.expect(!entry.in_current_folder);
            try std.testing.expectEqual(FolderSource.unknown, entry.folder_source);
            try std.testing.expect(entry.folder == null);
        } else if (std.mem.eql(u8, entry.id, sid_legacy_only.asSlice())) {
            saw_legacy = true;
            try std.testing.expect(!entry.in_current_folder);
            try std.testing.expectEqual(FolderSource.recorded, entry.folder_source);
            try std.testing.expectEqualStrings(canon_b, entry.folder.?);
        }
    }
    try std.testing.expect(saw_a and saw_b and saw_gone and saw_unknown and saw_legacy);

    const recent = try listSessionsAllFolders(work_a, shared_root, legacy_root, .{ .modified_after_ms = 1 }, a);
    defer recent.deinit(a);
    for (recent.sessions) |entry| {
        try std.testing.expect(!std.mem.eql(u8, entry.id, sid_unknown.asSlice()));
    }

    if (@import("builtin").os.tag != .windows and ppaths.uid() != 0) {
        const locked_dir = try std.fmt.allocPrint(a, "{s}/projects/fedcba9876543210", .{shared_path});
        defer a.free(locked_dir);
        try util_fs.mkdirParents(locked_dir);
        const locked_z = try a.dupeZ(u8, locked_dir);
        defer a.free(locked_z);
        _ = pfs.chmod(locked_z.ptr, 0o000);
        defer _ = pfs.chmod(locked_z.ptr, 0o700);

        const partial = try listSessionsAllFolders(work_a, shared_root, legacy_root, .{}, a);
        defer partial.deinit(a);
        try std.testing.expectEqual(@as(usize, 1), partial.unreadable_folders);
        try std.testing.expectEqual(@as(usize, 5), partial.sessions.len);

        const projects_dir = try std.fmt.allocPrintSentinel(a, "{s}/projects", .{shared_path}, 0);
        defer a.free(projects_dir);
        _ = pfs.chmod(projects_dir.ptr, 0o000);
        defer _ = pfs.chmod(projects_dir.ptr, 0o700);
        try std.testing.expectError(error.RootUnreadable, listSessionsAllFolders(work_a, shared_root, legacy_root, .{}, a));
    }
}

test "listSessionsAllFolders recognizes MetaWork 0.3.12 automatic folders without folder.json and bounds workspace scan" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(io, &root_buf)];

    const fake_home = try std.fmt.allocPrint(a, "{s}/home", .{base});
    defer a.free(fake_home);
    const sessions_path = try std.fmt.allocPrint(a, "{s}/sessions", .{base});
    defer a.free(sessions_path);
    const current_work = try std.fmt.allocPrint(a, "{s}/my-project", .{base});
    defer a.free(current_work);
    try util_fs.mkdirParents(fake_home);
    try util_fs.mkdirParents(sessions_path);
    try util_fs.mkdirParents(current_work);

    const saved_home = try ppaths.envOwned(a, "HOME");
    defer {
        defer if (saved_home) |v| a.free(v);
        ppaths.setEnvUtf8("HOME", saved_home) catch {};
    }
    const saved_appdata = if (@import("builtin").os.tag == .windows) try ppaths.envOwned(a, "APPDATA") else null;
    defer {
        defer if (saved_appdata) |v| a.free(v);
        if (@import("builtin").os.tag == .windows) ppaths.setEnvUtf8("APPDATA", saved_appdata) catch {};
    }
    const saved_xdg = if (@import("builtin").os.tag == .linux) try ppaths.envOwned(a, "XDG_CONFIG_HOME") else null;
    defer {
        defer if (saved_xdg) |v| a.free(v);
        if (@import("builtin").os.tag == .linux) ppaths.setEnvUtf8("XDG_CONFIG_HOME", saved_xdg) catch {};
    }

    try ppaths.setEnvUtf8("HOME", fake_home);
    const ws_root = switch (@import("builtin").os.tag) {
        .macos => try std.fmt.allocPrint(a, "{s}/Library/Application Support/MetaWork/Data/workspaces", .{fake_home}),
        .windows => blk: {
            const appdata = try std.fmt.allocPrint(a, "{s}\\AppData\\Roaming", .{fake_home});
            defer a.free(appdata);
            try ppaths.setEnvUtf8("APPDATA", appdata);
            break :blk try std.fmt.allocPrint(a, "{s}\\MetaWork\\Data\\workspaces", .{appdata});
        },
        else => blk: {
            try ppaths.setEnvUtf8("XDG_CONFIG_HOME", null);
            break :blk try std.fmt.allocPrint(a, "{s}/.config/MetaWork/Data/workspaces", .{fake_home});
        },
    };
    defer a.free(ws_root);

    const mw_auto_dir = try std.fmt.allocPrint(a, "{s}/task-uuid-0312", .{ws_root});
    defer a.free(mw_auto_dir);
    try util_fs.mkdirParents(mw_auto_dir);

    const canon_mw = try canonicalSessionCwd(a, mw_auto_dir);
    defer a.free(canon_mw);
    const mw_hash = try sessionCwdHash(a, mw_auto_dir);
    const sid_mw = genSessionId();
    const mw_session_dir = try std.fmt.allocPrint(a, "{s}/projects/{s}/{s}", .{ sessions_path, mw_hash[0..], sid_mw.asSlice() });
    defer a.free(mw_session_dir);
    try util_fs.mkdirParents(mw_session_dir);
    try writeTestFile(a, mw_session_dir, "meta.json", "{\"format_version\":1,\"writer_product\":\"metawork\",\"creator_product\":\"metawork\",\"model\":\"m\",\"last_modified_ns\":5000,\"message_count\":2,\"title_guess\":\"metawork task without folder\",\"compact_boundary\":0,\"compact_summary\":null}\n");
    try writeTestFile(a, mw_session_dir, "transcript.jsonl", "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"metawork task without folder\"}]}\n");

    const res = try listSessionsAllFolders(current_work, .{ .path = sessions_path }, null, .{}, a);
    defer res.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), res.sessions.len);
    try std.testing.expectEqualStrings(sid_mw.asSlice(), res.sessions[0].id);
    try std.testing.expect(!res.sessions[0].in_current_folder);
    try std.testing.expectEqual(FolderSource.metawork_automatic, res.sessions[0].folder_source);
    try std.testing.expectEqualStrings(canon_mw, res.sessions[0].folder.?);

    const capped = try listSessionsAllFolders(current_work, .{ .path = sessions_path }, null, .{ .max_metawork_workspace_scan = 0 }, a);
    defer capped.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), capped.sessions.len);
    try std.testing.expectEqual(FolderSource.unknown, capped.sessions[0].folder_source);
    try std.testing.expect(capped.sessions[0].folder == null);
}

test "listSessionsAllFolders hides deleted sessions in unknown dirs and prefers canonical over legacy copies" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(io, &root_buf)];

    const sessions_path = try std.fmt.allocPrint(a, "{s}/sessions", .{base});
    defer a.free(sessions_path);
    const work_a = try std.fmt.allocPrint(a, "{s}/work-a", .{base});
    defer a.free(work_a);
    const work_b = try std.fmt.allocPrint(a, "{s}/work-b", .{base});
    defer a.free(work_b);
    try util_fs.mkdirParents(sessions_path);
    try util_fs.mkdirParents(work_a);
    try util_fs.mkdirParents(work_b);

    const root_sr: StateRoot = .{ .path = sessions_path };
    const sid_deleted = genSessionId();
    const unknown_hash = "0000111122223333";
    const unknown_dir = try std.fmt.allocPrint(a, "{s}/projects/{s}/{s}", .{ sessions_path, unknown_hash, sid_deleted.asSlice() });
    defer a.free(unknown_dir);
    try util_fs.mkdirParents(unknown_dir);
    try writeTestFile(a, unknown_dir, "meta.json", "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":5000,\"message_count\":1,\"title_guess\":\"deleted legacy\",\"compact_boundary\":0,\"compact_summary\":null}\n");
    try writeTestFile(a, unknown_dir, "transcript.jsonl", "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"deleted legacy\"}]}\n");
    var marker: DeletionMarker = .init(a, sessions_path, sid_deleted);
    try marker.write();

    const sid_dup = genSessionId();
    const canon_b = try canonicalSessionCwd(a, work_b);
    defer a.free(canon_b);
    const canon_b_hash = try sessionCwdHash(a, work_b);
    const legacy_b_raw = try std.fmt.allocPrint(a, "{s}/", .{canon_b});
    defer a.free(legacy_b_raw);
    const legacy_b_hash = hashCwd(legacy_b_raw);

    const canon_dir = try std.fmt.allocPrint(a, "{s}/projects/{s}/{s}", .{ sessions_path, canon_b_hash[0..], sid_dup.asSlice() });
    defer a.free(canon_dir);
    try util_fs.mkdirParents(canon_dir);
    ensureFolderRecord(a, root_sr, canon_b);
    try writeTestFile(a, canon_dir, "meta.json", "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":10500000,\"message_count\":2,\"archived\":true,\"title_guess\":\"canonical archived\",\"compact_boundary\":0,\"compact_summary\":null}\n");
    try writeTestFile(a, canon_dir, "transcript.jsonl", "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"canonical archived\"}]}\n");

    const legacy_dir = try std.fmt.allocPrint(a, "{s}/projects/{s}/{s}", .{ sessions_path, legacy_b_hash[0..], sid_dup.asSlice() });
    defer a.free(legacy_dir);
    try util_fs.mkdirParents(legacy_dir);
    try writeTestFile(a, legacy_dir, "meta.json", "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":25000000,\"message_count\":1,\"archived\":false,\"title_guess\":\"stale legacy unarchived\",\"compact_boundary\":0,\"compact_summary\":null}\n");
    try writeTestFile(a, legacy_dir, "transcript.jsonl", "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"stale legacy unarchived\"}]}\n");

    const res = try listSessionsAllFolders(null, root_sr, null, .{}, a);
    defer res.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), res.sessions.len);
    try std.testing.expectEqualStrings(sid_dup.asSlice(), res.sessions[0].id);
    try std.testing.expect(res.sessions[0].archived);
    try std.testing.expect(!res.sessions[0].in_current_folder);

    const filtered = try listSessionsAllFolders(null, root_sr, null, .{ .modified_after_ms = 20 }, a);
    defer filtered.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), filtered.sessions.len);

    const before_inc = try listSessionsAllFolders(null, root_sr, null, .{ .modified_before_ms = 10 }, a);
    defer before_inc.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), before_inc.sessions.len);
    try std.testing.expectEqualStrings(sid_dup.asSlice(), before_inc.sessions[0].id);

    const before_exc = try listSessionsAllFolders(null, root_sr, null, .{ .modified_before_ms = 9 }, a);
    defer before_exc.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), before_exc.sessions.len);
}

test "deleting shared copy while another process holds legacy run lease keeps legacy tool-result blobs" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const T = TwoCopies;
    var rig: T = undefined;
    try rig.init(.{ T.first, T.plain }, .{ T.first, T.plain });
    defer rig.deinit();

    const blob_dir = try std.fmt.allocPrint(a, "{s}/agentcore/sessions/{s}/tool-results/sha256", .{ rig.legacy_root, rig.sid.asSlice() });
    defer a.free(blob_dir);
    try util_fs.mkdirParents(blob_dir);
    const blob_name = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef.blob";
    try writeTestFile(a, blob_dir, blob_name, "saved-tool-output");
    const blob_path_z = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ blob_dir, blob_name }, 0);
    defer a.free(blob_path_z);
    try std.testing.expect(pfs.exists(blob_path_z.ptr));

    const flock_script =
        "import fcntl, sys, time\n" ++
        "f = open(sys.argv[1], 'r+b')\n" ++
        "fcntl.flock(f.fileno(), fcntl.LOCK_EX)\n" ++
        "sys.stdout.write('L\\n')\n" ++
        "sys.stdout.flush()\n" ++
        "time.sleep(5)\n";

    {
        var sl = try session_lock.SessionLock.acquire(rig.legacy);
        sl.release();
        const session_lock_path = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ rig.legacy, session_lock.FILE_NAME }, 0);
        defer a.free(session_lock_path);
        const touch_fd = pfs.open(session_lock_path.ptr, .{ .ACCMODE = .RDWR, .CREAT = true }, @as(std.c.mode_t, 0o600));
        try std.testing.expect(touch_fd >= 0);
        _ = pfs.close(touch_fd);
        defer pfs.unlinkPath(session_lock_path.ptr) catch {};

        var sl_holder = try std.process.spawn(std.testing.io, .{
            .argv = &.{ "python3", "-c", flock_script, session_lock_path },
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        defer sl_holder.kill(std.testing.io);
        const sl_stdout = sl_holder.stdout orelse return error.TestUnexpectedResult;
        var ready: [1]u8 = undefined;
        while (try sl_stdout.readStreaming(std.testing.io, &.{&ready}) == 0) {}

        try std.testing.expectError(error.SessionOpen, deleteSessionIfUnchanged(
            a,
            .{ .path = rig.shared_root },
            .{ .path = rig.legacy_root },
            T.cwd,
            rig.sid,
            null,
        ));
        try std.testing.expect(hasTranscriptFile(rig.shared));
        try std.testing.expect(hasTranscriptFile(rig.legacy));
        try std.testing.expect(pfs.exists(blob_path_z.ptr));
    }

    {
        var j = try run_journal.Journal.init(rig.legacy, rig.sid);
        j.deinit();
    }
    const lease_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ rig.legacy, run_journal.LOCK_FILE_NAME });
    defer a.free(lease_path);

    {
        var lease_holder = try std.process.spawn(std.testing.io, .{
            .argv = &.{ "python3", "-c", flock_script, lease_path },
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        defer lease_holder.kill(std.testing.io);
        const lease_stdout = lease_holder.stdout orelse return error.TestUnexpectedResult;
        var lease_ready: [1]u8 = undefined;
        while (try lease_stdout.readStreaming(std.testing.io, &.{&lease_ready}) == 0) {}

        var outcome = try deleteSessionIfUnchanged(
            a,
            .{ .path = rig.shared_root },
            .{ .path = rig.legacy_root },
            T.cwd,
            rig.sid,
            null,
        );
        defer outcome.deinit(a);

        const retained_path = outcome.legacy_retained orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(rig.legacy, retained_path);
        try std.testing.expect(!hasTranscriptFile(rig.shared));
        try std.testing.expect(hasTranscriptFile(rig.legacy));
        try std.testing.expect(pfs.exists(blob_path_z.ptr));
    }

    var cleanup = try deleteSessionIfUnchanged(
        a,
        .{ .path = rig.shared_root },
        .{ .path = rig.legacy_root },
        T.cwd,
        rig.sid,
        null,
    );
    defer cleanup.deinit(a);
    try std.testing.expect(cleanup.legacy_retained == null);
    try std.testing.expect(!hasTranscriptFile(rig.legacy));
    try std.testing.expect(!pfs.exists(blob_path_z.ptr));
}

test "deleting shared copy keeps legacy tool-result blobs while another cwd hash still has a legacy copy" {
    const a = std.testing.allocator;
    const T = TwoCopies;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const shared_root = try std.fmt.allocPrint(a, "{s}/shared", .{base});
    defer a.free(shared_root);
    const legacy_root = try std.fmt.allocPrint(a, "{s}/legacy", .{base});
    defer a.free(legacy_root);
    const cwd_a = try std.fmt.allocPrint(a, "{s}/cwd-a", .{base});
    defer a.free(cwd_a);
    const cwd_b = try std.fmt.allocPrint(a, "{s}/cwd-b", .{base});
    defer a.free(cwd_b);
    try util_fs.mkdirParents(cwd_a);
    try util_fs.mkdirParents(cwd_b);

    const sid = genSessionId();
    const shared_a = try sessionDir(a, .{ .path = shared_root }, cwd_a, sid);
    defer a.free(shared_a);
    const legacy_b = try sessionDir(a, .{ .path = legacy_root }, cwd_b, sid);
    defer a.free(legacy_b);
    for ([_][]const u8{ shared_a, legacy_b }) |dir| {
        try util_fs.mkdirParents(dir);
        try writeTestFile(a, dir, "transcript.jsonl", T.first);
        try writeTestFile(a, dir, "meta.json", T.plain);
    }

    const blob_dir = try std.fmt.allocPrint(a, "{s}/agentcore/sessions/{s}/tool-results/sha256", .{ legacy_root, sid.asSlice() });
    defer a.free(blob_dir);
    try util_fs.mkdirParents(blob_dir);
    const blob_name = "1123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef.blob";
    try writeTestFile(a, blob_dir, blob_name, "other-cwd-tool-output");
    const blob_path_z = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ blob_dir, blob_name }, 0);
    defer a.free(blob_path_z);

    var outcome = try deleteSessionEverywhere(
        a,
        .{ .path = shared_root },
        .{ .path = legacy_root },
        cwd_a,
        sid,
    );
    defer outcome.deinit(a);
    try std.testing.expect(outcome.legacy_retained == null);
    try std.testing.expect(!hasTranscriptFile(shared_a));
    try std.testing.expect(hasTranscriptFile(legacy_b));
    try std.testing.expect(pfs.exists(blob_path_z.ptr));

    var cleanup = try deleteSessionEverywhere(
        a,
        .{ .path = shared_root },
        .{ .path = legacy_root },
        cwd_b,
        sid,
    );
    defer cleanup.deinit(a);
    try std.testing.expect(cleanup.legacy_retained == null);
    try std.testing.expect(!hasTranscriptFile(legacy_b));
    try std.testing.expect(!pfs.exists(blob_path_z.ptr));
}

test "legacy tool-result blob cleanup skips unreadable or symlinked legacy projects directories" {
    if (@import("builtin").os.tag == .windows or std.c.geteuid() == 0) return error.SkipZigTest;
    const a = std.testing.allocator;
    const T = TwoCopies;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const shared_root = try std.fmt.allocPrint(a, "{s}/shared", .{base});
    defer a.free(shared_root);
    const legacy_root = try std.fmt.allocPrint(a, "{s}/legacy", .{base});
    defer a.free(legacy_root);
    const cwd = try std.fmt.allocPrint(a, "{s}/work", .{base});
    defer a.free(cwd);
    try util_fs.mkdirParents(cwd);

    const sid = genSessionId();
    const shared_dir = try sessionDir(a, .{ .path = shared_root }, cwd, sid);
    defer a.free(shared_dir);
    try util_fs.mkdirParents(shared_dir);
    try writeTestFile(a, shared_dir, "transcript.jsonl", T.first);
    try writeTestFile(a, shared_dir, "meta.json", T.plain);

    const legacy_projects_z = try std.fmt.allocPrintSentinel(a, "{s}/projects", .{legacy_root}, 0);
    defer a.free(legacy_projects_z);
    try util_fs.mkdirParents(legacy_projects_z);

    const ext_proj_z = try std.fmt.allocPrintSentinel(a, "{s}/external-proj", .{base}, 0);
    defer a.free(ext_proj_z);
    try util_fs.mkdirParents(ext_proj_z);
    const link_proj_z = try std.fmt.allocPrintSentinel(a, "{s}/0123456789abcdef", .{legacy_projects_z}, 0);
    defer a.free(link_proj_z);
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlink(ext_proj_z.ptr, link_proj_z.ptr));

    const blob_dir = try std.fmt.allocPrint(a, "{s}/agentcore/sessions/{s}/tool-results/sha256", .{ legacy_root, sid.asSlice() });
    defer a.free(blob_dir);
    try util_fs.mkdirParents(blob_dir);
    const blob_name = "2123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef.blob";
    try writeTestFile(a, blob_dir, blob_name, "guarded-tool-output");
    const blob_path_z = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ blob_dir, blob_name }, 0);
    defer a.free(blob_path_z);

    var outcome = try deleteSessionEverywhere(
        a,
        .{ .path = shared_root },
        .{ .path = legacy_root },
        cwd,
        sid,
    );
    defer outcome.deinit(a);
    try std.testing.expect(outcome.legacy_retained == null);
    try std.testing.expect(pfs.exists(blob_path_z.ptr));

    try pfs.unlinkPath(link_proj_z.ptr);
    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(legacy_projects_z.ptr, 0));
    {
        defer _ = pfs.chmod(legacy_projects_z.ptr, 0o700);
        removeLegacyAgentcoreBlobs(a, legacy_root, sid);
        try std.testing.expect(pfs.exists(blob_path_z.ptr));
    }

    removeLegacyAgentcoreBlobs(a, legacy_root, sid);
    try std.testing.expect(!pfs.exists(blob_path_z.ptr));
}

test "removeHiddenCopies returns retained legacy directory and preserves legacy tool-result blobs" {
    if (@import("builtin").os.tag == .windows or std.c.geteuid() == 0) return error.SkipZigTest;
    const a = std.testing.allocator;
    const T = TwoCopies;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const shared_root = try std.fmt.allocPrint(a, "{s}/shared", .{base});
    defer a.free(shared_root);
    const legacy_root = try std.fmt.allocPrint(a, "{s}/legacy", .{base});
    defer a.free(legacy_root);
    const real_cwd_z = try std.fmt.allocPrintSentinel(a, "{s}/real-cwd", .{base}, 0);
    defer a.free(real_cwd_z);
    const link_cwd_z = try std.fmt.allocPrintSentinel(a, "{s}/link-cwd", .{base}, 0);
    defer a.free(link_cwd_z);
    try util_fs.mkdirParents(real_cwd_z);
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlink(real_cwd_z.ptr, link_cwd_z.ptr));

    const sid = genSessionId();
    const hashes = try sessionCwdHashes(a, link_cwd_z);
    const legacy_hashes = hashes.legacySlice();
    try std.testing.expect(legacy_hashes.len >= 1);
    const legacy_canonical = try sessionDirForHash(a, .{ .path = legacy_root }, hashes.canonical[0..], sid);
    defer a.free(legacy_canonical);
    const legacy_link = try sessionDirForHash(a, .{ .path = legacy_root }, legacy_hashes[0][0..], sid);
    defer a.free(legacy_link);
    for ([_][]const u8{ legacy_canonical, legacy_link }) |dir| {
        try util_fs.mkdirParents(dir);
        try writeTestFile(a, dir, "transcript.jsonl", T.first);
        try writeTestFile(a, dir, "meta.json", T.plain);
    }

    const blob_dir = try std.fmt.allocPrint(a, "{s}/agentcore/sessions/{s}/tool-results/sha256", .{ legacy_root, sid.asSlice() });
    defer a.free(blob_dir);
    try util_fs.mkdirParents(blob_dir);
    const blob_name = "3123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef.blob";
    try writeTestFile(a, blob_dir, blob_name, "hidden-retained-output");
    const blob_path_z = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ blob_dir, blob_name }, 0);
    defer a.free(blob_path_z);

    var marker: DeletionMarker = .init(a, shared_root, sid);
    try marker.write();

    const legacy_link_parent = std.fs.path.dirname(legacy_link) orelse return error.TestUnexpectedResult;
    const legacy_link_parent_z = try a.dupeZ(u8, legacy_link_parent);
    defer a.free(legacy_link_parent_z);
    const legacy_link_z = try a.dupeZ(u8, legacy_link);
    defer a.free(legacy_link_z);
    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(legacy_link_z.ptr, 0o500));
    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(legacy_link_parent_z.ptr, 0o500));
    {
        defer {
            _ = pfs.chmod(legacy_link_parent_z.ptr, 0o700);
            _ = pfs.chmod(legacy_link_z.ptr, 0o700);
        }
        var outcome = try deleteSessionEverywhere(
            a,
            .{ .path = shared_root },
            .{ .path = legacy_root },
            link_cwd_z,
            sid,
        );
        defer outcome.deinit(a);
        const retained_path = outcome.legacy_retained orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(legacy_link, retained_path);
        try std.testing.expect(!hasTranscriptFile(legacy_canonical));
        try std.testing.expect(hasTranscriptFile(legacy_link));
        try std.testing.expect(pfs.exists(blob_path_z.ptr));
    }

    var cleanup = try deleteSessionEverywhere(
        a,
        .{ .path = shared_root },
        .{ .path = legacy_root },
        link_cwd_z,
        sid,
    );
    defer cleanup.deinit(a);
    try std.testing.expect(cleanup.legacy_retained == null);
    try std.testing.expect(!hasTranscriptFile(legacy_link));
    try std.testing.expect(!pfs.exists(blob_path_z.ptr));
}

test "legacy tool-result blob cleanup refuses symlinked agentcore directories while supporting symlinked legacy root" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const T = TwoCopies;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const shared_root = try std.fmt.allocPrint(a, "{s}/shared", .{base});
    defer a.free(shared_root);
    const cwd = try std.fmt.allocPrint(a, "{s}/work", .{base});
    defer a.free(cwd);
    try util_fs.mkdirParents(cwd);

    const legacy_root1 = try std.fmt.allocPrint(a, "{s}/legacy-link-agentcore", .{base});
    defer a.free(legacy_root1);
    try util_fs.mkdirParents(legacy_root1);
    const ext_agentcore_z = try std.fmt.allocPrintSentinel(a, "{s}/external-agentcore", .{base}, 0);
    defer a.free(ext_agentcore_z);
    const sid1 = genSessionId();
    const ext_blob1_dir = try std.fmt.allocPrint(a, "{s}/sessions/{s}/tool-results/sha256", .{ ext_agentcore_z, sid1.asSlice() });
    defer a.free(ext_blob1_dir);
    try util_fs.mkdirParents(ext_blob1_dir);
    const blob1_name = "5123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef.blob";
    try writeTestFile(a, ext_blob1_dir, blob1_name, "external-agentcore-blob");
    const ext_blob1_path_z = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ ext_blob1_dir, blob1_name }, 0);
    defer a.free(ext_blob1_path_z);
    const link_agentcore_z = try std.fmt.allocPrintSentinel(a, "{s}/agentcore", .{legacy_root1}, 0);
    defer a.free(link_agentcore_z);
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlink(ext_agentcore_z.ptr, link_agentcore_z.ptr));
    const shared1 = try sessionDir(a, .{ .path = shared_root }, cwd, sid1);
    defer a.free(shared1);
    try util_fs.mkdirParents(shared1);
    try writeTestFile(a, shared1, "transcript.jsonl", T.first);
    try writeTestFile(a, shared1, "meta.json", T.plain);

    var outcome1 = try deleteSessionEverywhere(
        a,
        .{ .path = shared_root },
        .{ .path = legacy_root1 },
        cwd,
        sid1,
    );
    defer outcome1.deinit(a);
    try std.testing.expect(outcome1.legacy_retained == null);
    try std.testing.expect(!hasTranscriptFile(shared1));
    try std.testing.expect(pfs.exists(ext_blob1_path_z.ptr));

    const legacy_root2 = try std.fmt.allocPrint(a, "{s}/legacy-link-sessions", .{base});
    defer a.free(legacy_root2);
    const legacy2_agentcore = try std.fmt.allocPrint(a, "{s}/agentcore", .{legacy_root2});
    defer a.free(legacy2_agentcore);
    try util_fs.mkdirParents(legacy2_agentcore);
    const ext_sessions_z = try std.fmt.allocPrintSentinel(a, "{s}/external-sessions", .{base}, 0);
    defer a.free(ext_sessions_z);
    const sid2 = genSessionId();
    const ext_blob2_dir = try std.fmt.allocPrint(a, "{s}/{s}/tool-results/sha256", .{ ext_sessions_z, sid2.asSlice() });
    defer a.free(ext_blob2_dir);
    try util_fs.mkdirParents(ext_blob2_dir);
    const blob2_name = "6123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef.blob";
    try writeTestFile(a, ext_blob2_dir, blob2_name, "external-sessions-blob");
    const ext_blob2_path_z = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ ext_blob2_dir, blob2_name }, 0);
    defer a.free(ext_blob2_path_z);
    const link_sessions_z = try std.fmt.allocPrintSentinel(a, "{s}/sessions", .{legacy2_agentcore}, 0);
    defer a.free(link_sessions_z);
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlink(ext_sessions_z.ptr, link_sessions_z.ptr));
    const shared2 = try sessionDir(a, .{ .path = shared_root }, cwd, sid2);
    defer a.free(shared2);
    try util_fs.mkdirParents(shared2);
    try writeTestFile(a, shared2, "transcript.jsonl", T.first);
    try writeTestFile(a, shared2, "meta.json", T.plain);

    var outcome2 = try deleteSessionEverywhere(
        a,
        .{ .path = shared_root },
        .{ .path = legacy_root2 },
        cwd,
        sid2,
    );
    defer outcome2.deinit(a);
    try std.testing.expect(outcome2.legacy_retained == null);
    try std.testing.expect(!hasTranscriptFile(shared2));
    try std.testing.expect(pfs.exists(ext_blob2_path_z.ptr));

    const real_legacy_root_z = try std.fmt.allocPrintSentinel(a, "{s}/real-legacy-root", .{base}, 0);
    defer a.free(real_legacy_root_z);
    const sid3 = genSessionId();
    const real_blob3_session_z = try std.fmt.allocPrintSentinel(a, "{s}/agentcore/sessions/{s}", .{ real_legacy_root_z, sid3.asSlice() }, 0);
    defer a.free(real_blob3_session_z);
    const real_blob3_dir = try std.fmt.allocPrint(a, "{s}/tool-results/sha256", .{real_blob3_session_z});
    defer a.free(real_blob3_dir);
    try util_fs.mkdirParents(real_blob3_dir);
    const blob3_name = "7123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef.blob";
    try writeTestFile(a, real_blob3_dir, blob3_name, "symlinked-legacy-root-blob");
    const real_blob3_path_z = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ real_blob3_dir, blob3_name }, 0);
    defer a.free(real_blob3_path_z);
    const link_legacy_root_z = try std.fmt.allocPrintSentinel(a, "{s}/link-legacy-root", .{base}, 0);
    defer a.free(link_legacy_root_z);
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlink(real_legacy_root_z.ptr, link_legacy_root_z.ptr));

    const dangling_proj_dir = try std.fmt.allocPrint(a, "{s}/projects/0123456789abcdef", .{real_legacy_root_z});
    defer a.free(dangling_proj_dir);
    try util_fs.mkdirParents(dangling_proj_dir);
    const missing_target_z = try std.fmt.allocPrintSentinel(a, "{s}/missing-session-target", .{base}, 0);
    defer a.free(missing_target_z);
    const dangling_sess_z = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dangling_proj_dir, sid3.asSlice() }, 0);
    defer a.free(dangling_sess_z);
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlink(missing_target_z.ptr, dangling_sess_z.ptr));
    const link_legacy_root_slash = try std.fmt.allocPrint(a, "{s}/", .{link_legacy_root_z});
    defer a.free(link_legacy_root_slash);
    removeLegacyAgentcoreBlobs(a, link_legacy_root_slash, sid3);
    try std.testing.expect(pfs.exists(real_blob3_path_z.ptr));
    try pfs.unlinkPath(dangling_sess_z.ptr);

    const shared3 = try sessionDir(a, .{ .path = shared_root }, cwd, sid3);
    defer a.free(shared3);
    try util_fs.mkdirParents(shared3);
    try writeTestFile(a, shared3, "transcript.jsonl", T.first);
    try writeTestFile(a, shared3, "meta.json", T.plain);

    var outcome3 = try deleteSessionEverywhere(
        a,
        .{ .path = shared_root },
        .{ .path = link_legacy_root_z },
        cwd,
        sid3,
    );
    defer outcome3.deinit(a);
    try std.testing.expect(outcome3.legacy_retained == null);
    try std.testing.expect(!hasTranscriptFile(shared3));
    try std.testing.expect(!pfs.exists(real_blob3_path_z.ptr));
    try std.testing.expect(!pfs.exists(real_blob3_session_z.ptr));
}

test "removeHiddenCopies ignores absent legacy candidate directories and cleans legacy tool-result blobs" {
    const a = std.testing.allocator;
    const T = TwoCopies;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const legacy_root = try std.fmt.allocPrint(a, "{s}/legacy", .{base});
    defer a.free(legacy_root);
    const cwd_a = try std.fmt.allocPrint(a, "{s}/cwd-a", .{base});
    defer a.free(cwd_a);
    const cwd_b = try std.fmt.allocPrint(a, "{s}/cwd-b", .{base});
    defer a.free(cwd_b);
    try util_fs.mkdirParents(cwd_a);
    try util_fs.mkdirParents(cwd_b);

    const sid = genSessionId();
    const missing_legacy = try sessionDir(a, .{ .path = legacy_root }, cwd_a, sid);
    defer a.free(missing_legacy);
    const existing_legacy = try sessionDir(a, .{ .path = legacy_root }, cwd_b, sid);
    defer a.free(existing_legacy);
    try util_fs.mkdirParents(existing_legacy);
    try writeTestFile(a, existing_legacy, "transcript.jsonl", T.first);
    try writeTestFile(a, existing_legacy, "meta.json", T.plain);

    const blob_dir = try std.fmt.allocPrint(a, "{s}/agentcore/sessions/{s}/tool-results/sha256", .{ legacy_root, sid.asSlice() });
    defer a.free(blob_dir);
    try util_fs.mkdirParents(blob_dir);
    const blob_name = "4123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef.blob";
    try writeTestFile(a, blob_dir, blob_name, "absent-candidate-output");
    const blob_path_z = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ blob_dir, blob_name }, 0);
    defer a.free(blob_path_z);

    const empty_dirs: []const []u8 = &.{};
    const legacy_candidates = [_][]u8{ missing_legacy, existing_legacy };
    const candidate_groups = [_][]const []u8{ empty_dirs, &legacy_candidates };
    var outcome = try removeHiddenCopies(
        a,
        &candidate_groups,
        sid,
        legacy_root,
    );
    defer outcome.deinit(a);
    try std.testing.expect(outcome.legacy_retained == null);
    try std.testing.expect(!hasTranscriptFile(existing_legacy));
    try std.testing.expect(!pfs.exists(blob_path_z.ptr));
}
