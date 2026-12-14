const std = @import("std");
const builtin = @import("builtin");
const process = @import("platform").process;
const log = @import("metacodes-base").util.log;
const util_time = @import("metacodes-base").util.time;
const util_fs = @import("metacodes-base").util.fs;
const files = @import("files.zig");
const setup = @import("setup.zig");
const apple = @import("apple_terminal.zig");
const kit = @import("apple_live_kit.zig");
const testing = std.testing;

pub const copy_suffix = " (metacodes)";
pub const switch_other_tabs = false;
pub const forward_limit_ms: util_time.Millis = 10_000;
pub const rollback_limit_ms: util_time.Millis = 4_000;
const call_limit_ms: util_time.Millis = 5_000;
const poll_interval_ms: u64 = 250;
const unit = "\x1f";
const import_dir = "import";
const newline = setup.newline_sequence;
const max_copy_number = 999;

pub const Options = struct {
    copy_suffix: []const u8 = copy_suffix,
    switch_other_tabs: bool = switch_other_tabs,
    forward_limit_ms: util_time.Millis = forward_limit_ms,
    rollback_limit_ms: util_time.Millis = rollback_limit_ms,
    call_limit_ms: util_time.Millis = call_limit_ms,
};

pub const Session = struct {
    arena: std.mem.Allocator,
    store: apple.Store,
    dir: []const u8,
    tty: []const u8,
    options: Options = .{},
};

pub const Error = apple.Error || files.Error || util_fs.MkdirError || error{
    AutomationOff,
    ScriptFailed,
    ScriptTimedOut,
    BadInventory,
    OpenFailed,
    ImportFileFailed,
    ImportMissing,
    ImportRenamed,
    SwitchRefused,
    SelectRefused,
    VerifyFailed,
    JournalFailed,
    NoFreeCopyName,
};

pub const applescript =
    \\on run argv
    \\    set op to item 1 of argv
    \\    if op is "inventory" then return inventory()
    \\    if op is "switch" then return switchTab(item 2 of argv, item 3 of argv)
    \\    if op is "set-default" then return setDefault(item 2 of argv)
    \\    if op is "set-startup" then return setStartup(item 2 of argv)
    \\    if op is "delete" then return deleteProfile(item 2 of argv)
    \\    if op is "close" then return closeWindow(item 2 of argv, item 3 of argv, item 4 of argv)
    \\    if op is "raise" then return raiseWindow(item 2 of argv)
    \\    error "unknown operation"
    \\end run
    \\
    \\on inventory()
    \\    set sep to character id 31
    \\    set outLines to {}
    \\    set frontId to ""
    \\    tell application "Terminal"
    \\        set end of outLines to ("default" & sep & (name of default settings))
    \\        set end of outLines to ("startup" & sep & (name of startup settings))
    \\        try
    \\            set frontId to (id of front window) as text
    \\        end try
    \\        set end of outLines to ("front" & sep & frontId)
    \\        repeat with s in settings sets
    \\            set end of outLines to ("profile" & sep & (name of s))
    \\        end repeat
    \\        repeat with w in windows
    \\            try
    \\                set wid to (id of w) as text
    \\                repeat with i from 1 to (count of tabs of w)
    \\                    try
    \\                        set end of outLines to ("tab" & sep & wid & sep & (tty of tab i of w) & sep & (name of current settings of tab i of w))
    \\                    end try
    \\                end repeat
    \\            end try
    \\        end repeat
    \\    end tell
    \\    set AppleScript's text item delimiters to character id 10
    \\    set outText to outLines as text
    \\    set AppleScript's text item delimiters to ""
    \\    return outText
    \\end inventory
    \\
    \\on findTab(theTty)
    \\    tell application "Terminal"
    \\        repeat with w in windows
    \\            try
    \\                set wid to id of w
    \\                repeat with i from 1 to (count of tabs of w)
    \\                    try
    \\                        if (tty of tab i of w) is theTty then return {wid, i}
    \\                    end try
    \\                end repeat
    \\            end try
    \\        end repeat
    \\    end tell
    \\    error "no tab on that tty"
    \\end findTab
    \\
    \\on switchTab(theTty, profileName)
    \\    set found to my findTab(theTty)
    \\    set wid to item 1 of found
    \\    set idx to item 2 of found
    \\    tell application "Terminal"
    \\        set current settings of tab idx of window id wid to (first settings set whose name is profileName)
    \\    end tell
    \\    return "ok"
    \\end switchTab
    \\
    \\on setDefault(profileName)
    \\    tell application "Terminal"
    \\        set default settings to (first settings set whose name is profileName)
    \\    end tell
    \\    return "ok"
    \\end setDefault
    \\
    \\on setStartup(profileName)
    \\    tell application "Terminal"
    \\        set startup settings to (first settings set whose name is profileName)
    \\    end tell
    \\    return "ok"
    \\end setStartup
    \\
    \\on deleteProfile(profileName)
    \\    tell application "Terminal"
    \\        delete (first settings set whose name is profileName)
    \\    end tell
    \\    return "ok"
    \\end deleteProfile
    \\
    \\on closeWindow(winId, theTty, profileName)
    \\    set wid to winId as integer
    \\    tell application "Terminal"
    \\        set w to window id wid
    \\        if (count of tabs of w) is not 1 then return "kept"
    \\        set t to tab 1 of w
    \\        if (tty of t) is not theTty then return "kept"
    \\        if (name of current settings of t) is not profileName then return "kept"
    \\        close w
    \\    end tell
    \\    return "closed"
    \\end closeWindow
    \\
    \\on raiseWindow(winId)
    \\    set wid to winId as integer
    \\    tell application "Terminal"
    \\        set index of window id wid to 1
    \\    end tell
    \\    return "ok"
    \\end raiseWindow
;

pub const Tab = struct {
    window: []const u8,
    tty: []const u8,
    profile: []const u8,
};

pub const Inventory = struct {
    default: []const u8,
    startup: []const u8,
    front: []const u8,
    profiles: []const []const u8,
    tabs: []const Tab,
};

pub const Copy = struct {
    name: []const u8,
    original: []const u8,
    digest: ?[]const u8,
};

pub const Record = struct {
    complete: bool,
    tab_tty: []const u8,
    default_before: []const u8,
    startup_before: []const u8,
    copies: []const Copy,
};

pub const Prior = struct {
    copies: []const Copy = &.{},
    default_before: []const u8 = "",
    startup_before: []const u8 = "",
};

pub fn priorOf(record: Record) Prior {
    return .{ .copies = record.copies, .default_before = record.default_before, .startup_before = record.startup_before };
}

pub const Journal = struct {
    context: *anyopaque,
    write_fn: *const fn (context: *anyopaque, record: Record) error{JournalFailed}!void,

    pub fn write(self: Journal, record: Record) error{JournalFailed}!void {
        return self.write_fn(self.context, record);
    }
};

pub const Step = enum { script, open, import_file, import_missing, import_renamed, switch_tab, select_default, verify, journal };

pub const Refusal = enum { automation_off, no_answer, no_tab, unaddressable, conflict, start_command, missing_profile, journal };

pub const Done = struct {
    record: Record,
    window_left_open: bool,
};

pub const CopyUndo = enum { removed, gone, kept_changed, kept_no_original, kept_previous, failed };

pub const Undo = struct {
    outcomes: []const CopyUndo,
    remaining: []const Copy,
};

pub const RolledBack = struct {
    step: Step,
    undo: Undo,
    journal_kept: bool,
};

pub const Outcome = union(enum) {
    done: Done,
    already_set_up,
    refused: Refusal,
    rolled_back: RolledBack,
};

pub const Target = struct {
    copy: Copy,
    fresh: bool,
};

pub const Switch = struct {
    tty: []const u8,
    from: []const u8,
    to: []const u8,
};

pub const Plan = struct {
    everywhere: bool,
    copies: []const Target,
    default_before: []const u8,
    startup_before: []const u8,
    switched: []const Switch = &.{},
};

const Change = struct {
    from: []const u8,
    to: []const u8,
    existing: bool,
    before_digest: []const u8,
};

pub const Clock = struct {
    until: util_time.Millis,

    pub fn start(ms: util_time.Millis) Clock {
        return .{ .until = util_time.nowMs() + ms };
    }

    pub fn left(self: Clock, cap: util_time.Millis) util_time.Millis {
        return @min(cap, self.until - util_time.nowMs());
    }

    pub fn expired(self: Clock) bool {
        return util_time.nowMs() >= self.until;
    }
};

fn contains(items: []const []const u8, name: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item, name)) return true;
    }
    return false;
}

fn targetNamed(targets: []const Target, name: []const u8) bool {
    for (targets) |target| {
        if (std.mem.eql(u8, target.copy.name, name)) return true;
    }
    return false;
}

fn findTab(inv: Inventory, tty: []const u8) ?Tab {
    for (inv.tabs) |tab| {
        if (std.mem.eql(u8, tab.tty, tty)) return tab;
    }
    return null;
}

fn changeFor(changes: []const Change, name: []const u8) ?Change {
    for (changes) |change| {
        if (std.mem.eql(u8, change.from, name)) return change;
    }
    return null;
}

fn windowIds(arena: std.mem.Allocator, tabs: []const Tab) Error![]const []const u8 {
    var ids: std.ArrayList([]const u8) = .empty;
    for (tabs) |tab| {
        if (!contains(ids.items, tab.window)) try ids.append(arena, tab.window);
    }
    return ids.items;
}

fn tabsIn(tabs: []const Tab, window: []const u8) usize {
    var count: usize = 0;
    for (tabs) |tab| {
        if (std.mem.eql(u8, tab.window, window)) count += 1;
    }
    return count;
}

fn newProfiles(arena: std.mem.Allocator, now: []const []const u8, before: []const []const u8) Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (now) |name| {
        if (!contains(before, name)) try out.append(arena, name);
    }
    return out.items;
}

fn newTab(tabs: []const Tab, profile: []const u8, before_windows: []const []const u8) ?Tab {
    for (tabs) |tab| {
        if (std.mem.eql(u8, tab.profile, profile) and !contains(before_windows, tab.window)) return tab;
    }
    return null;
}

fn tempPath(s: Session, label: []const u8) Error![]const u8 {
    return std.fmt.allocPrint(s.arena, "{s}/{s}-{d}.plist", .{ s.dir, label, util_time.nowNs() });
}

fn zargv(arena: std.mem.Allocator, words: []const []const u8) Error![]?[*:0]const u8 {
    const z = try arena.alloc(?[*:0]const u8, words.len + 1);
    for (words, 0..) |word, i| z[i] = (try arena.dupeZ(u8, word)).ptr;
    z[words.len] = null;
    return z;
}

fn call(s: Session, op: []const u8, args: []const []const u8, limit: util_time.Millis) Error![]const u8 {
    const automation = s.store.automation orelse return error.AutomationOff;
    if (limit <= 0) return error.ScriptTimedOut;
    var words: std.ArrayList([]const u8) = .empty;
    try words.appendSlice(s.arena, &.{ automation.osascript, "-e", applescript, op });
    try words.appendSlice(s.arena, args);
    const cap = @min(limit, s.options.call_limit_ms);
    const captured = process.capture(try zargv(s.arena, words.items), s.arena, .{
        .timeout_ms = @intCast(cap),
        .inherit_env = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Timeout => {
            log.err("terminal_setup", "osascript {s} timed out after {d} ms", .{ op, cap });
            return error.ScriptTimedOut;
        },
        else => {
            log.err("terminal_setup", "osascript {s} could not run: {s}", .{ op, @errorName(err) });
            return error.ScriptFailed;
        },
    };
    if (captured.exit_code != 0 or !captured.capture_complete) {
        log.err("terminal_setup", "osascript {s} failed ({d}): {s}", .{ op, captured.exit_code, std.mem.trim(u8, captured.stderr, " \t\r\n") });
        return error.ScriptFailed;
    }
    return std.mem.trimEnd(u8, captured.stdout, "\n");
}

fn openFile(s: Session, limit: util_time.Millis, path: []const u8) Error!void {
    const automation = s.store.automation orelse return error.AutomationOff;
    if (limit <= 0) return error.ScriptTimedOut;
    const cap = @min(limit, s.options.call_limit_ms);
    const captured = process.capture(try zargv(s.arena, &.{ automation.open, "-a", "Terminal", path }), s.arena, .{
        .timeout_ms = @intCast(cap),
        .inherit_env = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Timeout => {
            log.err("terminal_setup", "open timed out after {d} ms", .{cap});
            return error.ScriptTimedOut;
        },
        else => {
            log.err("terminal_setup", "open could not run: {s}", .{@errorName(err)});
            return error.OpenFailed;
        },
    };
    if (captured.exit_code != 0) {
        log.err("terminal_setup", "open failed (exit {d})", .{captured.exit_code});
        return error.OpenFailed;
    }
}

pub fn inventory(s: Session) Error!Inventory {
    return inventoryWithin(s, Clock.start(s.options.call_limit_ms));
}

fn inventoryWithin(s: Session, clock: Clock) Error!Inventory {
    const text = try call(s, "inventory", &.{}, clock.left(s.options.call_limit_ms));
    var profiles: std.ArrayList([]const u8) = .empty;
    var tabs: std.ArrayList(Tab) = .empty;
    var inv = Inventory{ .default = "", .startup = "", .front = "", .profiles = &.{}, .tabs = &.{} };
    var rows = std.mem.splitScalar(u8, text, '\n');
    while (rows.next()) |row| {
        if (row.len == 0) continue;
        var fields: [4][]const u8 = undefined;
        var count: usize = 0;
        var parts = std.mem.splitScalar(u8, row, unit[0]);
        while (parts.next()) |part| {
            if (count == fields.len) return error.BadInventory;
            fields[count] = part;
            count += 1;
        }
        if (count < 2) return error.BadInventory;
        const tag = fields[0];
        if (std.mem.eql(u8, tag, "default") and count == 2) {
            inv.default = fields[1];
        } else if (std.mem.eql(u8, tag, "startup") and count == 2) {
            inv.startup = fields[1];
        } else if (std.mem.eql(u8, tag, "front") and count == 2) {
            inv.front = fields[1];
        } else if (std.mem.eql(u8, tag, "profile") and count == 2) {
            try profiles.append(s.arena, fields[1]);
        } else if (std.mem.eql(u8, tag, "tab") and count == 4) {
            try tabs.append(s.arena, .{ .window = fields[1], .tty = fields[2], .profile = fields[3] });
        } else return error.BadInventory;
    }
    inv.profiles = profiles.items;
    inv.tabs = tabs.items;
    return inv;
}

pub fn switchTab(s: Session, tty: []const u8, profile: []const u8) Error!void {
    _ = try call(s, "switch", &.{ tty, profile }, s.options.call_limit_ms);
}

fn digestOf(s: Session, export_path: []const u8, name: []const u8) Error!?[]const u8 {
    const key = (try apple.profileKeypath(s.arena, name, "")) orelse return null;
    const part = try tempPath(s, "part");
    defer files.remove(part);
    const prefs = apple.Prefs{ .arena = s.arena, .store = s.store, .path = export_path };
    if (!(try prefs.extractXml(key, part))) return null;
    const bytes = try files.read(s.arena, part);
    var hash: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    return try s.arena.dupe(u8, &std.fmt.bytesToHex(hash, .lower));
}

fn digestNow(s: Session, name: []const u8) Error!?[]const u8 {
    const path = try tempPath(s, "digest");
    defer files.remove(path);
    const prefs = try apple.Prefs.exportTo(s.arena, s.store, path);
    return digestOf(s, prefs.path, name);
}

fn savedNow(s: Session, name: []const u8) Error!bool {
    const path = try tempPath(s, "saved");
    defer files.remove(path);
    const prefs = try apple.Prefs.exportTo(s.arena, s.store, path);
    return saved(s, prefs, name);
}

fn saved(s: Session, prefs: apple.Prefs, name: []const u8) Error!bool {
    const key = (try apple.profileKeypath(s.arena, name, "")) orelse return true;
    return (try prefs.typeOf(key)) != null;
}

fn addressable(name: []const u8) bool {
    if (name.len == 0 or name[0] == '@') return false;
    for (name) |c| {
        if (c < 0x20 or c == 0x7f or c == '/' or c == ':' or c == '\\') return false;
    }
    return true;
}

fn copyName(s: Session, original: []const u8, n: usize) Error![]const u8 {
    const suffix = s.options.copy_suffix;
    if (n == 1) return std.fmt.allocPrint(s.arena, "{s}{s}", .{ original, suffix });
    if (suffix.len > 0 and suffix[suffix.len - 1] == ')') {
        return std.fmt.allocPrint(s.arena, "{s}{s} {d})", .{ original, suffix[0 .. suffix.len - 1], n });
    }
    return std.fmt.allocPrint(s.arena, "{s}{s} {d}", .{ original, suffix, n });
}

fn freeCopyName(s: Session, inv: Inventory, prefs: apple.Prefs, prior: []const Copy, original: []const u8) Error![]const u8 {
    var n: usize = 1;
    while (n <= max_copy_number) : (n += 1) {
        const candidate = try copyName(s, original, n);
        if (contains(inv.profiles, candidate)) continue;
        if (try saved(s, prefs, candidate)) continue;
        if (priorNamed(prior, candidate)) continue;
        return candidate;
    }
    return error.NoFreeCopyName;
}

fn priorNamed(prior: []const Copy, name: []const u8) bool {
    for (prior) |copy| {
        if (std.mem.eql(u8, copy.name, name)) return true;
    }
    return false;
}

fn mapped(s: Session, prefs: apple.Prefs, name: []const u8) Error!bool {
    const key = (try apple.profileKeypath(s.arena, name, ".keyMapBoundKeys." ++ apple.shift_return)) orelse return false;
    const value = (try prefs.string(key)) orelse return false;
    return std.mem.eql(u8, value, newline);
}

fn commandSet(s: Session, prefs: apple.Prefs, name: []const u8) Error!bool {
    const command = (try apple.profileKeypath(s.arena, name, ".CommandString")) orelse return true;
    if ((try prefs.typeOf(command)) != null) {
        const text = (try prefs.string(command)) orelse return true;
        if (text.len > 0) return true;
    }
    const shell = (try apple.profileKeypath(s.arena, name, ".RunCommandAsShell")) orelse return true;
    const raw = (try apple.plutilOut(s.arena, &.{ "-extract", shell, "raw", "-o", "-", prefs.path })) orelse return false;
    return std.mem.eql(u8, raw, "true") or std.mem.eql(u8, raw, "1");
}

const Verdict = union(enum) {
    unchanged,
    refused: Refusal,
    change: Change,
};

fn create(s: Session, prefs: apple.Prefs, inv: Inventory, prior: []const Copy, name: []const u8) Error!Verdict {
    return .{ .change = .{ .from = name, .to = try freeCopyName(s, inv, prefs, prior, name), .existing = false, .before_digest = "" } };
}

fn classify(s: Session, prefs: apple.Prefs, inv: Inventory, prior: []const Copy, name: []const u8) Error!Verdict {
    if (!addressable(name)) return .{ .refused = .unaddressable };
    for (prior) |copy| {
        if (!std.mem.eql(u8, copy.original, name) or !contains(inv.profiles, copy.name)) continue;
        if (try mapped(s, prefs, copy.name)) return .{ .change = .{ .from = name, .to = copy.name, .existing = true, .before_digest = "" } };
    }
    const base = (try apple.profileKeypath(s.arena, name, "")) orelse return .{ .refused = .unaddressable };
    const base_kind = try prefs.typeOf(base);
    if (base_kind == null or !std.mem.eql(u8, base_kind.?, "dictionary")) return .{ .refused = .missing_profile };
    if (try commandSet(s, prefs, name)) return .{ .refused = .start_command };
    const map = (try apple.profileKeypath(s.arena, name, ".keyMapBoundKeys")) orelse return .{ .refused = .unaddressable };
    const map_kind = (try prefs.typeOf(map)) orelse return create(s, prefs, inv, prior, name);
    if (!std.mem.eql(u8, map_kind, "dictionary")) return .{ .refused = .conflict };
    const key = (try apple.profileKeypath(s.arena, name, ".keyMapBoundKeys." ++ apple.shift_return)) orelse return .{ .refused = .unaddressable };
    if ((try prefs.typeOf(key)) == null) return create(s, prefs, inv, prior, name);
    const value = (try prefs.string(key)) orelse return .{ .refused = .conflict };
    if (std.mem.eql(u8, value, newline)) return .unchanged;
    return .{ .refused = .conflict };
}

fn importFile(s: Session, export_path: []const u8, original: []const u8, copy: []const u8) Error![]const u8 {
    const key = (try apple.profileKeypath(s.arena, original, "")) orelse return error.ImportFileFailed;
    const part = try tempPath(s, "part");
    defer files.remove(part);
    const prefs = apple.Prefs{ .arena = s.arena, .store = s.store, .path = export_path };
    if (!(try prefs.extractXml(key, part))) return error.ImportFileFailed;
    try apple.plutilEdit(s.arena, &.{ "-replace", "name", "-string", copy, part });
    const target = try std.fmt.allocPrint(s.arena, "{s}/{s}/{s}.terminal", .{ s.dir, import_dir, copy });
    const map_kind = try apple.plutilOut(s.arena, &.{ "-type", "keyMapBoundKeys", part });
    if (map_kind == null) {
        const builtin_map = try apple.builtInMap(s.arena, s.store);
        try apple.plutilEdit(s.arena, &.{ "-insert", "keyMapBoundKeys", "-json", builtin_map, part });
        try apple.plutilEdit(s.arena, &.{ "-insert", "keyMapBoundKeys." ++ apple.shift_return, "-string", newline, part });
    } else if (std.mem.eql(u8, map_kind.?, "dictionary")) {
        const key_kind = try apple.plutilOut(s.arena, &.{ "-type", "keyMapBoundKeys." ++ apple.shift_return, part });
        if (key_kind == null) {
            try apple.plutilEdit(s.arena, &.{ "-insert", "keyMapBoundKeys." ++ apple.shift_return, "-string", newline, part });
        } else {
            const value = (try apple.plutilOut(s.arena, &.{ "-extract", "keyMapBoundKeys." ++ apple.shift_return, "raw", "-o", "-", part })) orelse return error.ImportFileFailed;
            if (!std.mem.eql(u8, value, newline)) return error.ImportFileFailed;
        }
    } else return error.ImportFileFailed;
    try apple.plutilEdit(s.arena, &.{ "-convert", "binary1", "-o", target, part });
    return target;
}

const Run = struct {
    s: Session,
    clock: Clock,
    tab: Tab,
    last: Inventory,
    default_before: []const u8,
    startup_before: []const u8,
    default_record: []const u8,
    startup_record: []const u8,
    changes: []const Change,
    targets: std.ArrayList(Target),
    untouched: []const Copy,
    switched: std.ArrayList(Switch),
    export_before: apple.Prefs,
    journal: Journal,
    left_open: bool,

    fn inventory(self: *Run) Error!Inventory {
        self.last = try inventoryWithin(self.s, self.clock);
        return self.last;
    }

    fn callBy(self: *Run, op: []const u8, args: []const []const u8) Error![]const u8 {
        return call(self.s, op, args, self.clock.left(self.s.options.call_limit_ms));
    }

    fn callAs(self: *Run, op: []const u8, args: []const []const u8, failure: Error) Error!void {
        _ = self.callBy(op, args) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return failure,
        };
    }

    fn allCopies(self: *Run) Error![]const Copy {
        var copies: std.ArrayList(Copy) = .empty;
        for (self.targets.items) |target| try copies.append(self.s.arena, target.copy);
        try copies.appendSlice(self.s.arena, self.untouched);
        return copies.items;
    }

    fn writeJournal(self: *Run, complete: bool) Error!void {
        try self.journal.write(.{
            .complete = complete,
            .tab_tty = self.s.tty,
            .default_before = self.default_record,
            .startup_before = self.startup_record,
            .copies = try self.allCopies(),
        });
    }

    fn awaitImport(self: *Run, expected: []const u8, before: []const []const u8) Error![]const u8 {
        while (true) {
            if (self.clock.expired()) return error.ImportMissing;
            const inv = self.inventory() catch |err| switch (err) {
                error.ScriptTimedOut => return error.ImportMissing,
                else => return err,
            };
            const added = try newProfiles(self.s.arena, inv.profiles, before);
            if (contains(added, expected)) return expected;
            if (added.len > 0) return added[0];
            util_time.sleepMs(poll_interval_ms);
        }
    }

    fn closeImported(self: *Run, name: []const u8, before_windows: []const []const u8) Error!void {
        const inv = self.last;
        const tab = newTab(inv.tabs, name, before_windows) orelse {
            self.left_open = true;
            return;
        };
        if (tabsIn(inv.tabs, tab.window) != 1) {
            self.left_open = true;
            return;
        }
        const answer = self.callBy("close", &.{ tab.window, tab.tty, name }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                self.left_open = true;
                return;
            },
        };
        if (!std.mem.eql(u8, answer, "closed")) self.left_open = true;
    }

    fn raiseOurs(self: *Run) Error!void {
        const inv = try self.inventory();
        if (std.mem.eql(u8, inv.front, self.tab.window) or tabsIn(inv.tabs, self.tab.window) == 0) return;
        _ = self.callBy("raise", &.{self.tab.window}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => "",
        };
    }

    fn createCopy(self: *Run, index: usize) Error!void {
        const copy = self.targets.items[index].copy;
        const before = self.last;
        const before_windows = try windowIds(self.s.arena, before.tabs);
        const file = try importFile(self.s, self.export_before.path, copy.original, copy.name);
        defer files.remove(file);
        try openFile(self.s, self.clock.left(self.s.options.call_limit_ms), file);
        const actual = try self.awaitImport(copy.name, before.profiles);
        self.targets.items[index].copy.name = actual;
        const digest = (try digestNow(self.s, actual)) orelse return error.ImportMissing;
        self.targets.items[index].copy.digest = digest;
        try self.writeJournal(false);
        try self.closeImported(actual, before_windows);
        try self.raiseOurs();
        if (!std.mem.eql(u8, actual, copy.name)) return error.ImportRenamed;
    }

    fn switchOne(self: *Run, tty: []const u8, from: []const u8, to: []const u8) Error!void {
        try self.switched.append(self.s.arena, .{ .tty = tty, .from = from, .to = to });
        try self.callAs("switch", &.{ tty, to }, error.SwitchRefused);
    }

    fn switchTabs(self: *Run) Error!void {
        for (self.changes) |change| {
            if (std.mem.eql(u8, change.from, self.tab.profile)) try self.switchOne(self.tab.tty, change.from, change.to);
            if (!self.s.options.switch_other_tabs) continue;
            for (self.last.tabs) |tab| {
                if (!std.mem.eql(u8, tab.tty, self.tab.tty) and std.mem.eql(u8, tab.profile, change.from)) {
                    try self.switchOne(tab.tty, change.from, change.to);
                }
            }
        }
    }

    fn selectDefaults(self: *Run) Error!void {
        if (changeFor(self.changes, self.default_before)) |change| try self.callAs("set-default", &.{change.to}, error.SelectRefused);
        if (changeFor(self.changes, self.startup_before)) |change| try self.callAs("set-startup", &.{change.to}, error.SelectRefused);
    }

    fn verify(self: *Run) Error!void {
        const inv = try self.inventory();
        const now_tab = findTab(inv, self.tab.tty) orelse return error.VerifyFailed;
        if (changeFor(self.changes, self.tab.profile)) |change| {
            if (!std.mem.eql(u8, now_tab.profile, change.to)) return error.VerifyFailed;
        }
        if (changeFor(self.changes, self.default_before)) |change| {
            if (!std.mem.eql(u8, inv.default, change.to)) return error.VerifyFailed;
        }
        if (changeFor(self.changes, self.startup_before)) |change| {
            if (!std.mem.eql(u8, inv.startup, change.to)) return error.VerifyFailed;
        }
        var names: std.ArrayList([]const u8) = .empty;
        for (self.targets.items) |target| {
            if (!contains(inv.profiles, target.copy.name)) return error.VerifyFailed;
            try names.append(self.s.arena, target.copy.name);
        }
        const after_path = try tempPath(self.s, "after");
        defer files.remove(after_path);
        const after = try apple.Prefs.exportTo(self.s.arena, self.s.store, after_path);
        const mapped_path = try tempPath(self.s, "mapped");
        defer files.remove(mapped_path);
        if (!(try apple.verify(self.s.arena, self.s.store, mapped_path, names.items))) return error.VerifyFailed;
        for (self.changes) |change| {
            const now = (try digestOf(self.s, after.path, change.from)) orelse return error.VerifyFailed;
            if (!std.mem.eql(u8, now, change.before_digest)) return error.VerifyFailed;
        }
    }

    fn forward(self: *Run) Error!void {
        for (0..self.targets.items.len) |i| {
            if (self.targets.items[i].fresh) try self.createCopy(i);
        }
        try self.switchTabs();
        try self.selectDefaults();
        try self.verify();
        try self.writeJournal(true);
    }
};

fn stepOf(err: Error) Step {
    return switch (err) {
        error.ImportMissing => .import_missing,
        error.ImportRenamed => .import_renamed,
        error.SwitchRefused => .switch_tab,
        error.SelectRefused => .select_default,
        error.VerifyFailed => .verify,
        error.JournalFailed => .journal,
        error.OpenFailed => .open,
        error.ImportFileFailed => .import_file,
        else => .script,
    };
}

pub fn setUp(s: Session, prior_state: Prior, journal: Journal) Error!Outcome {
    if (s.store.automation == null) return .{ .refused = .automation_off };
    const prior = prior_state.copies;
    const clock = Clock.start(s.options.forward_limit_ms);
    try util_fs.mkdirParents(try std.fmt.allocPrint(s.arena, "{s}/{s}", .{ s.dir, import_dir }));
    const inv = inventoryWithin(s, clock) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .{ .refused = .no_answer },
    };
    const tab = findTab(inv, s.tty) orelse return .{ .refused = .no_tab };
    const before_path = try tempPath(s, "before");
    defer files.remove(before_path);
    const before = try apple.Prefs.exportTo(s.arena, s.store, before_path);

    var names: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ inv.default, inv.startup, tab.profile }) |name| {
        if (name.len == 0 or contains(names.items, name)) continue;
        try names.append(s.arena, name);
    }
    var changes: std.ArrayList(Change) = .empty;
    for (names.items) |name| {
        switch (try classify(s, before, inv, prior, name)) {
            .unchanged => {},
            .refused => |why| return .{ .refused = why },
            .change => |change| {
                const digest = (try digestOf(s, before.path, name)) orelse return .{ .refused = .missing_profile };
                var with_digest = change;
                with_digest.before_digest = digest;
                try changes.append(s.arena, with_digest);
            },
        }
    }
    if (changes.items.len == 0) return .already_set_up;

    var targets: std.ArrayList(Target) = .empty;
    for (changes.items) |change| {
        var target: Target = .{ .copy = .{ .name = change.to, .original = change.from, .digest = null }, .fresh = true };
        if (change.existing) {
            for (prior) |copy| {
                if (std.mem.eql(u8, copy.name, change.to)) target = .{ .copy = copy, .fresh = false };
            }
        }
        try targets.append(s.arena, target);
    }
    var untouched: std.ArrayList(Copy) = .empty;
    for (prior) |copy| {
        if (!targetNamed(targets.items, copy.name)) try untouched.append(s.arena, copy);
    }

    var run: Run = .{
        .s = s,
        .clock = clock,
        .tab = tab,
        .last = inv,
        .default_before = inv.default,
        .startup_before = inv.startup,
        .default_record = persisted(inv.default, prior, prior_state.default_before),
        .startup_record = persisted(inv.startup, prior, prior_state.startup_before),
        .changes = changes.items,
        .targets = targets,
        .untouched = untouched.items,
        .switched = .empty,
        .export_before = before,
        .journal = journal,
        .left_open = false,
    };
    run.writeJournal(false) catch return .{ .refused = .journal };
    run.forward() catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => |e| return .{ .rolled_back = try rollback(s, &run, stepOf(e)) },
    };
    return .{ .done = .{
        .record = .{
            .complete = true,
            .tab_tty = s.tty,
            .default_before = run.default_record,
            .startup_before = run.startup_record,
            .copies = try run.allCopies(),
        },
        .window_left_open = run.left_open,
    } };
}

fn persisted(current: []const u8, copies: []const Copy, before: []const u8) []const u8 {
    for (copies) |copy| {
        if (std.mem.eql(u8, copy.name, current)) return if (before.len > 0) before else copy.original;
    }
    return current;
}

fn rollback(s: Session, run: *Run, step: Step) Error!RolledBack {
    const report = try undo(s, .{
        .everywhere = false,
        .copies = run.targets.items,
        .default_before = run.default_before,
        .startup_before = run.startup_before,
        .switched = run.switched.items,
    }, Clock.start(s.options.rollback_limit_ms));
    var copies: std.ArrayList(Copy) = .empty;
    try copies.appendSlice(s.arena, report.remaining);
    try copies.appendSlice(s.arena, run.untouched);
    const journal_kept = if (run.journal.write(.{
        .complete = false,
        .tab_tty = s.tty,
        .default_before = run.default_record,
        .startup_before = run.startup_record,
        .copies = copies.items,
    })) |_| true else |_| false;
    return .{ .step = step, .undo = report, .journal_kept = journal_kept };
}

fn referenced(inv: Inventory, name: []const u8) bool {
    if (std.mem.eql(u8, inv.default, name) or std.mem.eql(u8, inv.startup, name)) return true;
    for (inv.tabs) |tab| {
        if (std.mem.eql(u8, tab.profile, name)) return true;
    }
    return false;
}

fn modified(s: Session, copy: Copy) Error!bool {
    const stored = copy.digest orelse return false;
    const now = (try digestNow(s, copy.name)) orelse return true;
    return !std.mem.eql(u8, now, stored);
}

fn restoreTarget(before: []const u8, copy: Copy, inv: Inventory) []const u8 {
    if (before.len > 0 and !std.mem.eql(u8, before, copy.name) and contains(inv.profiles, before)) return before;
    return copy.original;
}

fn revert(s: Session, clock: Clock, inv: Inventory, plan: Plan, copy: Copy, all_tabs: bool) Error!void {
    for (inv.tabs) |tab| {
        if (!std.mem.eql(u8, tab.profile, copy.name)) continue;
        if (all_tabs) {
            _ = try call(s, "switch", &.{ tab.tty, copy.original }, clock.left(s.options.call_limit_ms));
            continue;
        }
        for (plan.switched) |entry| {
            if (!std.mem.eql(u8, entry.tty, tab.tty) or !std.mem.eql(u8, entry.to, copy.name)) continue;
            _ = try call(s, "switch", &.{ tab.tty, entry.from }, clock.left(s.options.call_limit_ms));
        }
    }
    if (std.mem.eql(u8, inv.default, copy.name) and (all_tabs or !std.mem.eql(u8, plan.default_before, copy.name))) {
        _ = try call(s, "set-default", &.{restoreTarget(plan.default_before, copy, inv)}, clock.left(s.options.call_limit_ms));
    }
    if (std.mem.eql(u8, inv.startup, copy.name) and (all_tabs or !std.mem.eql(u8, plan.startup_before, copy.name))) {
        _ = try call(s, "set-startup", &.{restoreTarget(plan.startup_before, copy, inv)}, clock.left(s.options.call_limit_ms));
    }
}

fn undoOne(s: Session, clock: Clock, inv: Inventory, plan: Plan, target: Target) Error!CopyUndo {
    const copy = target.copy;
    if (!contains(inv.profiles, copy.name)) return .gone;
    if (!target.fresh) {
        try revert(s, clock, inv, plan, copy, false);
        return .kept_previous;
    }
    const changed = try modified(s, copy);
    if (changed or !contains(inv.profiles, copy.original)) {
        if (!plan.everywhere) try revert(s, clock, inv, plan, copy, false);
        return if (changed) .kept_changed else .kept_no_original;
    }
    try revert(s, clock, inv, plan, copy, true);
    const current = try inventoryWithin(s, clock);
    if (referenced(current, copy.name)) return .failed;
    _ = try call(s, "delete", &.{copy.name}, clock.left(s.options.call_limit_ms));
    const after = try inventoryWithin(s, clock);
    if (contains(after.profiles, copy.name)) return .failed;
    if (try savedNow(s, copy.name)) return .failed;
    return .removed;
}

pub fn undo(s: Session, plan: Plan, clock: Clock) Error!Undo {
    const outcomes = try s.arena.alloc(CopyUndo, plan.copies.len);
    const inv = inventoryWithin(s, clock) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            @memset(outcomes, .failed);
            return .{ .outcomes = outcomes, .remaining = try remainingOf(s.arena, plan.copies, outcomes) };
        },
    };
    for (plan.copies, outcomes) |target, *outcome| {
        outcome.* = undoOne(s, clock, inv, plan, target) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => .failed,
        };
    }
    return .{ .outcomes = outcomes, .remaining = try remainingOf(s.arena, plan.copies, outcomes) };
}

fn remainingOf(arena: std.mem.Allocator, targets: []const Target, outcomes: []const CopyUndo) Error![]const Copy {
    var rest: std.ArrayList(Copy) = .empty;
    for (targets, outcomes) |target, outcome| {
        switch (outcome) {
            .removed, .gone => {},
            else => try rest.append(arena, target.copy),
        }
    }
    return rest.items;
}

pub fn restorePlan(arena: std.mem.Allocator, record: Record) Error!Plan {
    const targets = try arena.alloc(Target, record.copies.len);
    for (record.copies, targets) |copy, *target| target.* = .{ .copy = copy, .fresh = true };
    return .{
        .everywhere = true,
        .copies = targets,
        .default_before = record.default_before,
        .startup_before = record.startup_before,
    };
}

test "apple live: the default store refuses before anything can start osascript" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var b = try Bench.open(&.{});
    defer b.deinit();
    const session: Session = .{ .arena = b.arena(), .store = .{ .domain = b.fake.domain }, .dir = b.fake.dir, .tty = "/dev/ttys001" };
    try testing.expectError(error.AutomationOff, inventory(session));
    var recorder: Recorder = .{};
    const outcome = try setUp(session, .{}, recorder.journal());
    try testing.expectEqual(Refusal.automation_off, outcome.refused);
    try testing.expectEqual(@as(usize, 0), recorder.writes);
    try testing.expect(!b.fake.callsExist(b.arena()));
}

const Recorder = struct {
    writes: usize = 0,
    last: ?Record = null,

    fn journal(self: *Recorder) Journal {
        return .{ .context = self, .write_fn = write };
    }

    fn write(context: *anyopaque, record: Record) error{JournalFailed}!void {
        const self: *Recorder = @ptrCast(@alignCast(context));
        self.writes += 1;
        self.last = record;
    }
};

const Bench = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    fake: kit.Fake,

    fn open(faults: []const []const u8) !Bench {
        var tmp = testing.tmpDir(.{});
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = try tmp.dir.realPath(testing.io, &buf);
        const root = try arena_state.allocator().dupe(u8, buf[0..n]);
        const fake = try kit.Fake.install(arena_state.allocator(), root);
        try fake.reset(arena_state.allocator(), faults);
        return .{ .tmp = tmp, .arena_state = arena_state, .fake = fake };
    }

    fn deinit(self: *Bench) void {
        self.tmp.cleanup();
        self.arena_state.deinit();
    }

    fn arena(self: *Bench) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    fn session(self: *Bench, tty: []const u8, limit_ms: util_time.Millis) Session {
        return .{ .arena = self.arena(), .store = self.fake.store, .dir = self.fake.dir, .tty = tty, .options = .{
            .forward_limit_ms = limit_ms,
            .call_limit_ms = 30_000,
            .rollback_limit_ms = 30_000,
        } };
    }

    fn tightSession(self: *Bench, tty: []const u8, limit_ms: util_time.Millis) Session {
        return .{ .arena = self.arena(), .store = self.fake.store, .dir = self.fake.dir, .tty = tty, .options = .{ .forward_limit_ms = limit_ms } };
    }

    fn exportTo(self: *Bench, label: []const u8) !apple.Prefs {
        const path = try std.fmt.allocPrint(self.arena(), "{s}/{s}.plist", .{ self.fake.root, label });
        return apple.Prefs.exportTo(self.arena(), self.fake.store, path);
    }

    fn edit(self: *Bench, args: []const []const u8) !void {
        const prefs = try self.exportTo("edit");
        var all: std.ArrayList([]const u8) = .empty;
        try all.appendSlice(self.arena(), args);
        try all.append(self.arena(), prefs.path);
        try apple.plutilEdit(self.arena(), all.items);
        try prefs.importBack();
    }

    fn profileXml(self: *Bench, name: []const u8) ![]u8 {
        const prefs = try self.exportTo("profile-xml");
        const key = (try apple.profileKeypath(self.arena(), name, "")).?;
        const out = try std.fmt.allocPrint(self.arena(), "{s}/profile-xml.part", .{self.fake.root});
        try testing.expect(try prefs.extractXml(key, out));
        return files.read(self.arena(), out);
    }

    fn inventory(self: *Bench) !Inventory {
        return inventoryWithin(self.session("/dev/ttys001", 60_000), Clock.start(60_000));
    }

    fn setFaults(self: *Bench, faults: []const []const u8) !void {
        try self.fake.setFaults(self.arena(), faults);
    }
};

fn summary(arena: std.mem.Allocator, inv: Inventory) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, try std.fmt.allocPrint(arena, "default={s};startup={s};", .{ inv.default, inv.startup }));
    for (inv.profiles) |profile| try out.appendSlice(arena, try std.fmt.allocPrint(arena, "profile={s};", .{profile}));
    for (inv.tabs) |tab| try out.appendSlice(arena, try std.fmt.allocPrint(arena, "tab={s},{s},{s};", .{ tab.window, tab.tty, tab.profile }));
    return out.items;
}

fn tabProfile(inv: Inventory, tty: []const u8) []const u8 {
    return findTab(inv, tty).?.profile;
}

const copy_name = "Basic (metacodes)";

fn setUpOk(b: *Bench, recorder: *Recorder) !Done {
    const outcome = try setUp(b.session("/dev/ttys001", 60_000), .{}, recorder.journal());
    return switch (outcome) {
        .done => |done| done,
        .rolled_back => |rolled| {
            std.debug.print("setUp rolled back at step {s}\n", .{@tagName(rolled.step)});
            return error.TestUnexpectedResult;
        },
        .refused => |why| {
            std.debug.print("setUp refused: {s}\n", .{@tagName(why)});
            return error.TestUnexpectedResult;
        },
        .already_set_up => error.TestUnexpectedResult,
    };
}

test "apple live: a set-up copies the profile, switches this tab and the defaults, and closes the import window" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var b = try Bench.open(&.{});
    defer b.deinit();
    const basic_before = try b.profileXml("Basic");
    var recorder: Recorder = .{};
    const done = try setUpOk(&b, &recorder);

    try testing.expect(!done.window_left_open);
    try testing.expect(done.record.complete);
    try testing.expectEqualStrings("Basic", done.record.default_before);
    try testing.expectEqualStrings("Basic", done.record.startup_before);
    try testing.expectEqual(@as(usize, 1), done.record.copies.len);
    try testing.expectEqualStrings(copy_name, done.record.copies[0].name);
    try testing.expectEqualStrings("Basic", done.record.copies[0].original);
    try testing.expect(done.record.copies[0].digest != null);
    try testing.expectEqual(@as(usize, 3), recorder.writes);

    const inv = try b.inventory();
    try testing.expectEqualStrings(copy_name, inv.default);
    try testing.expectEqualStrings(copy_name, inv.startup);
    try testing.expectEqualStrings(copy_name, tabProfile(inv, "/dev/ttys001"));
    try testing.expectEqualStrings("Basic", tabProfile(inv, "/dev/ttys002"));
    try testing.expectEqual(@as(usize, 2), inv.tabs.len);
    try testing.expect(contains(inv.profiles, copy_name));

    try testing.expectEqualStrings(basic_before, try b.profileXml("Basic"));
    const prefs = try b.exportTo("after-setup");
    const map_key = (try apple.profileKeypath(b.arena(), copy_name, ".keyMapBoundKeys." ++ apple.shift_return)).?;
    try testing.expectEqualStrings(newline, (try prefs.string(map_key)).?);
    const copy_map = (try prefs.json((try apple.profileKeypath(b.arena(), copy_name, ".keyMapBoundKeys")).?)).?;
    const copy_keys = try std.json.parseFromSliceLeaky(std.json.Value, b.arena(), copy_map, .{});
    const base_keys = try std.json.parseFromSliceLeaky(std.json.Value, b.arena(), try apple.builtInMap(b.arena(), b.fake.store), .{});
    try testing.expectEqual(base_keys.object.count() + 1, copy_keys.object.count());
}

test "apple live: undo removes the copy and leaves the domain as it was" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var b = try Bench.open(&.{});
    defer b.deinit();
    const domain_before = try b.fake.exportBytes(b.arena());
    var recorder: Recorder = .{};
    const done = try setUpOk(&b, &recorder);
    const report = try undo(b.session("/dev/ttys001", 60_000), try restorePlan(b.arena(), done.record), Clock.start(60_000));
    try testing.expectEqual(CopyUndo.removed, report.outcomes[0]);
    try testing.expectEqual(@as(usize, 0), report.remaining.len);
    const inv = try b.inventory();
    try testing.expectEqualStrings("Basic", inv.default);
    try testing.expectEqualStrings("Basic", inv.startup);
    try testing.expectEqualStrings("Basic", tabProfile(inv, "/dev/ttys001"));
    try testing.expectEqualStrings("Basic", tabProfile(inv, "/dev/ttys002"));
    try testing.expectEqualStrings(domain_before, try b.fake.exportBytes(b.arena()));
}

test "apple live: undo keeps a changed copy, keeps a default the user chose, moves a tab back, and skips an incomplete copy's digest" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var b = try Bench.open(&.{});
    defer b.deinit();
    var recorder: Recorder = .{};

    _ = try setUpOk(&b, &recorder);
    try b.edit(&.{ "-replace", (try apple.profileKeypath(b.arena(), copy_name, ".columnCount")).?, "-integer", "99" });
    const kept = try undo(b.session("/dev/ttys001", 60_000), try restorePlan(b.arena(), recorder.last.?), Clock.start(60_000));
    try testing.expectEqual(CopyUndo.kept_changed, kept.outcomes[0]);
    try testing.expectEqual(@as(usize, 1), kept.remaining.len);
    try testing.expectEqualStrings(copy_name, tabProfile(try b.inventory(), "/dev/ttys001"));

    b.deinit();
    b = try Bench.open(&.{});
    recorder = .{};
    _ = try setUpOk(&b, &recorder);
    try b.edit(&.{ "-replace", "Default Window Settings", "-string", "Pro" });
    const chosen = try undo(b.session("/dev/ttys001", 60_000), try restorePlan(b.arena(), recorder.last.?), Clock.start(60_000));
    try testing.expectEqual(CopyUndo.removed, chosen.outcomes[0]);
    try testing.expectEqualStrings("Pro", (try b.inventory()).default);

    b.deinit();
    b = try Bench.open(&.{});
    recorder = .{};
    _ = try setUpOk(&b, &recorder);
    try b.edit(&.{ "-remove", (try apple.profileKeypath(b.arena(), copy_name, "")).? });
    const gone = try undo(b.session("/dev/ttys001", 60_000), try restorePlan(b.arena(), recorder.last.?), Clock.start(60_000));
    try testing.expectEqual(CopyUndo.gone, gone.outcomes[0]);

    b.deinit();
    b = try Bench.open(&.{});
    recorder = .{};
    _ = try setUpOk(&b, &recorder);
    try switchTab(b.session("/dev/ttys002", 60_000), "/dev/ttys002", copy_name);
    const moved = try undo(b.session("/dev/ttys001", 60_000), try restorePlan(b.arena(), recorder.last.?), Clock.start(60_000));
    try testing.expectEqual(CopyUndo.removed, moved.outcomes[0]);
    try testing.expectEqualStrings("Basic", tabProfile(try b.inventory(), "/dev/ttys002"));

    b.deinit();
    b = try Bench.open(&.{});
    recorder = .{};
    _ = try setUpOk(&b, &recorder);
    var incomplete = try restorePlan(b.arena(), recorder.last.?);
    const mutable = try b.arena().dupe(Target, incomplete.copies);
    mutable[0].copy.digest = null;
    incomplete.copies = mutable;
    const cleared = try undo(b.session("/dev/ttys001", 60_000), incomplete, Clock.start(60_000));
    try testing.expectEqual(CopyUndo.removed, cleared.outcomes[0]);
}

test "apple live: a step that fails puts the domain and the tabs back, and a window that stays open is only reported" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const cases = [_]struct { fault: []const u8, step: Step, limit: util_time.Millis, tight: bool }{
        .{ .fault = "switch_fails", .step = .switch_tab, .limit = 60_000, .tight = false },
        .{ .fault = "select_fails", .step = .select_default, .limit = 60_000, .tight = false },
        .{ .fault = "select_ignored", .step = .verify, .limit = 60_000, .tight = false },
        .{ .fault = "import_renamed", .step = .import_renamed, .limit = 60_000, .tight = false },
        .{ .fault = "import_never", .step = .import_missing, .limit = forward_limit_ms, .tight = true },
    };
    for (cases) |case| {
        var b = try Bench.open(&.{case.fault});
        defer b.deinit();
        const domain_before = try b.fake.exportBytes(b.arena());
        const inv_before = try summary(b.arena(), try b.inventory());
        var recorder: Recorder = .{};
        const started = util_time.nowMs();
        const session = if (case.tight) b.tightSession("/dev/ttys001", case.limit) else b.session("/dev/ttys001", case.limit);
        const outcome = try setUp(session, .{}, recorder.journal());
        if (case.tight) try testing.expect(util_time.nowMs() - started < 18_000);
        switch (outcome) {
            .rolled_back => |rolled| {
                try testing.expectEqual(case.step, rolled.step);
                try testing.expectEqual(@as(usize, 0), rolled.undo.remaining.len);
                try testing.expect(rolled.journal_kept);
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqualStrings(inv_before, try summary(b.arena(), try b.inventory()));
        try testing.expectEqualStrings(domain_before, try b.fake.exportBytes(b.arena()));
    }
}

test "apple live: a window that stays open or cannot be closed is reported, not a failure" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const faults = [_][]const u8{ "close_stays", "close_fails" };
    for (faults) |fault| {
        var b = try Bench.open(&.{fault});
        defer b.deinit();
        var recorder: Recorder = .{};
        const done = try setUpOk(&b, &recorder);
        try testing.expect(done.window_left_open);
        try testing.expectEqual(@as(usize, 3), (try b.inventory()).tabs.len);
    }
}

test "apple live: an import that merges into an existing window is reported as left open" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var b = try Bench.open(&.{"import_merges"});
    defer b.deinit();
    var recorder: Recorder = .{};
    const done = try setUpOk(&b, &recorder);
    try testing.expect(done.window_left_open);
    const inv = try b.inventory();
    try testing.expectEqual(@as(usize, 3), inv.tabs.len);
    try testing.expectEqualStrings(copy_name, tabProfile(inv, "/dev/ttys001"));
}

test "apple live: a merged import is put back when a later step fails" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var b = try Bench.open(&.{ "import_merges", "switch_fails_once" });
    defer b.deinit();
    var recorder: Recorder = .{};
    const outcome = try setUp(b.session("/dev/ttys001", 60_000), .{}, recorder.journal());
    switch (outcome) {
        .rolled_back => |rolled| {
            try testing.expectEqual(Step.switch_tab, rolled.step);
            try testing.expectEqual(@as(usize, 0), rolled.undo.remaining.len);
        },
        else => return error.TestUnexpectedResult,
    }
    const inv = try b.inventory();
    try testing.expectEqual(@as(usize, 3), inv.tabs.len);
    for (inv.tabs) |tab| try testing.expectEqualStrings("Basic", tab.profile);
    try testing.expect(!contains(inv.profiles, copy_name));
}

test "apple live: a hung osascript is stopped at its time limit and its process is reaped" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var b = try Bench.open(&.{"hang_switch"});
    defer b.deinit();
    var recorder: Recorder = .{};
    const started = util_time.nowMs();
    const outcome = try setUp(.{ .arena = b.arena(), .store = b.fake.store, .dir = b.fake.dir, .tty = "/dev/ttys001", .options = .{ .forward_limit_ms = 60_000, .rollback_limit_ms = 30_000 } }, .{}, recorder.journal());
    try testing.expect(util_time.nowMs() - started < 18_000);
    switch (outcome) {
        .rolled_back => |rolled| {
            try testing.expectEqual(Step.switch_tab, rolled.step);
            try testing.expectEqual(@as(usize, 0), rolled.undo.remaining.len);
        },
        else => return error.TestUnexpectedResult,
    }
    const pid = try b.fake.hangPid(b.arena());
    try testing.expect(kit.Fake.exited(pid));
}

test "apple live: an inventory that refuses changes nothing" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var b = try Bench.open(&.{"inventory_refuses"});
    defer b.deinit();
    const domain_before = try b.fake.exportBytes(b.arena());
    var recorder: Recorder = .{};
    const outcome = try setUp(b.session("/dev/ttys001", 60_000), .{}, recorder.journal());
    try testing.expectEqual(Refusal.no_answer, outcome.refused);
    try testing.expectEqual(@as(usize, 0), recorder.writes);
    try testing.expectEqualStrings(domain_before, try b.fake.exportBytes(b.arena()));
}

test "apple live: a copy that cannot be deleted stays and the journal keeps it" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var b = try Bench.open(&.{ "switch_fails", "delete_fails" });
    defer b.deinit();
    var recorder: Recorder = .{};
    const outcome = try setUp(b.session("/dev/ttys001", 60_000), .{}, recorder.journal());
    switch (outcome) {
        .rolled_back => |rolled| {
            try testing.expectEqual(@as(usize, 1), rolled.undo.remaining.len);
            try testing.expect(rolled.journal_kept);
        },
        else => return error.TestUnexpectedResult,
    }
    try testing.expect(!recorder.last.?.complete);
    try testing.expectEqual(@as(usize, 1), recorder.last.?.copies.len);
    try testing.expectEqualStrings(copy_name, recorder.last.?.copies[0].name);
}

test "apple live: a delete that fails during undo is reported as a copy left behind" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var b = try Bench.open(&.{});
    defer b.deinit();
    var recorder: Recorder = .{};
    const done = try setUpOk(&b, &recorder);
    try b.setFaults(&.{"delete_fails"});
    const report = try undo(b.session("/dev/ttys001", 60_000), try restorePlan(b.arena(), done.record), Clock.start(60_000));
    try testing.expectEqual(CopyUndo.failed, report.outcomes[0]);
    try testing.expectEqual(@as(usize, 1), report.remaining.len);
}

test "apple live: a copy reused from an earlier run is never undone by a later run's rollback" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var b = try Bench.open(&.{});
    defer b.deinit();
    var recorder: Recorder = .{};
    const first = try setUpOk(&b, &recorder);
    try b.setFaults(&.{"switch_fails_once"});
    const outcome = try setUp(b.session("/dev/ttys002", 60_000), priorOf(first.record), recorder.journal());
    switch (outcome) {
        .rolled_back => |rolled| {
            try testing.expectEqual(Step.switch_tab, rolled.step);
            try testing.expectEqual(CopyUndo.kept_previous, rolled.undo.outcomes[0]);
        },
        else => return error.TestUnexpectedResult,
    }
    const inv = try b.inventory();
    try testing.expectEqualStrings(copy_name, tabProfile(inv, "/dev/ttys001"));
    try testing.expectEqualStrings(copy_name, inv.default);
    try testing.expectEqualStrings("Basic", tabProfile(inv, "/dev/ttys002"));
    try testing.expect(contains(inv.profiles, copy_name));
    try testing.expectEqual(@as(usize, 1), recorder.last.?.copies.len);
    try testing.expect(!recorder.last.?.complete);
}

test "apple live: a later set-up keeps copies it did not touch in the record" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var b = try Bench.open(&.{});
    defer b.deinit();
    var recorder: Recorder = .{};
    const first = try setUpOk(&b, &recorder);
    try b.edit(&.{ "-replace", "Default Window Settings", "-string", "Pro" });
    try b.edit(&.{ "-replace", "Startup Window Settings", "-string", "Pro" });
    switch (try setUp(b.session("/dev/ttys001", 60_000), priorOf(first.record), recorder.journal())) {
        .done => |done| {
            try testing.expectEqual(@as(usize, 2), done.record.copies.len);
            try testing.expect(priorNamed(done.record.copies, copy_name));
            try testing.expect(priorNamed(done.record.copies, "Pro (metacodes)"));
        },
        else => return error.TestUnexpectedResult,
    }
}

test "apple live: a copy whose Shift+Return mapping was removed is not reused" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var b = try Bench.open(&.{});
    defer b.deinit();
    var recorder: Recorder = .{};
    const first = try setUpOk(&b, &recorder);
    const key = (try apple.profileKeypath(b.arena(), copy_name, ".keyMapBoundKeys." ++ apple.shift_return)).?;
    try b.edit(&.{ "-remove", key });
    const outcome = try setUp(b.session("/dev/ttys002", 60_000), priorOf(first.record), recorder.journal());
    switch (outcome) {
        .done => |done| {
            const tab = tabProfile(try b.inventory(), "/dev/ttys002");
            try testing.expect(!std.mem.eql(u8, tab, copy_name));
            try testing.expectEqualStrings("Basic (metacodes 2)", tab);
            try testing.expectEqual(@as(usize, 3), done.record.copies.len);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "apple live: the command and run-as-shell settings decide whether a profile is refused" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var b = try Bench.open(&.{});
    defer b.deinit();
    try b.edit(&.{ "-insert", "Window Settings.Basic.CommandString", "-string", "" });
    try b.edit(&.{ "-insert", "Window Settings.Basic.RunCommandAsShell", "-bool", "NO" });
    var prefs = try b.exportTo("command-empty");
    const s = b.session("/dev/ttys001", 60_000);
    try testing.expectEqual(false, try commandSet(s, prefs, "Basic"));

    try b.edit(&.{ "-replace", "Window Settings.Basic.RunCommandAsShell", "-bool", "YES" });
    prefs = try b.exportTo("run-as-shell");
    try testing.expectEqual(true, try commandSet(s, prefs, "Basic"));

    try b.edit(&.{ "-replace", "Window Settings.Basic.RunCommandAsShell", "-bool", "NO" });
    try b.edit(&.{ "-replace", "Window Settings.Basic.CommandString", "-string", "echo hi" });
    prefs = try b.exportTo("command-set");
    try testing.expectEqual(true, try commandSet(s, prefs, "Basic"));

    var recorder: Recorder = .{};
    const outcome = try setUp(s, .{}, recorder.journal());
    switch (outcome) {
        .refused => |why| try testing.expectEqual(Refusal.start_command, why),
        else => return error.TestUnexpectedResult,
    }
}

test "apple live: copy names take the suffix as given and skip names that are saved already" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var b = try Bench.open(&.{});
    defer b.deinit();
    const options: Options = .{ .copy_suffix = " [x]", .forward_limit_ms = 60_000, .call_limit_ms = 30_000, .rollback_limit_ms = 30_000 };
    var recorder: Recorder = .{};
    const first_session: Session = .{ .arena = b.arena(), .store = b.fake.store, .dir = b.fake.dir, .tty = "/dev/ttys001", .options = options };
    switch (try setUp(first_session, .{}, recorder.journal())) {
        .done => |done| try testing.expectEqualStrings("Basic [x]", done.record.copies[0].name),
        else => return error.TestUnexpectedResult,
    }
    const second_session: Session = .{ .arena = b.arena(), .store = b.fake.store, .dir = b.fake.dir, .tty = "/dev/ttys002", .options = options };
    switch (try setUp(second_session, .{}, recorder.journal())) {
        .done => |done| try testing.expectEqualStrings("Basic [x] 2", done.record.copies[done.record.copies.len - 1].name),
        else => return error.TestUnexpectedResult,
    }
    const prefs = try b.exportTo("saved-names");
    const empty: Inventory = .{ .default = "", .startup = "", .front = "", .profiles = &.{}, .tabs = &.{} };
    try testing.expectEqualStrings("Basic [x] 3", try freeCopyName(second_session, empty, prefs, &.{}, "Basic"));
}

test "apple live: a name already saved in the preferences is not handed out again" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var b = try Bench.open(&.{});
    defer b.deinit();
    var recorder: Recorder = .{};
    _ = try setUpOk(&b, &recorder);
    const prefs = try b.exportTo("after-first");
    const empty: Inventory = .{ .default = "", .startup = "", .front = "", .profiles = &.{}, .tabs = &.{} };
    try testing.expectEqualStrings("Basic (metacodes 2)", try freeCopyName(b.session("/dev/ttys001", 60_000), empty, prefs, &.{}, "Basic"));
}

test "apple live: names and ttys reach osascript as argv and never as script text" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var b = try Bench.open(&.{});
    defer b.deinit();
    const weird = "Bob \"Q\" \\ 名字 'x'";
    try testing.expect(std.mem.indexOf(u8, applescript, weird) == null);
    try testing.expect(std.mem.indexOf(u8, applescript, "Basic") == null);
    try testing.expectError(error.ScriptFailed, switchTab(b.session("/dev/ttys001", 60_000), "/dev/ttys001", weird));
    try testing.expect(try b.fake.sawCall(b.arena(), "osascript", "switch", &.{ "/dev/ttys001", weird }));
}

test "apple live: a second set-up in another tab keeps the original defaults, so undo restores them and the domain is unchanged" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var b = try Bench.open(&.{});
    defer b.deinit();
    const domain_before = try b.fake.exportBytes(b.arena());
    var recorder: Recorder = .{};
    const first = try setUpOk(&b, &recorder);
    switch (try setUp(b.session("/dev/ttys002", 60_000), priorOf(first.record), recorder.journal())) {
        .done => |done| {
            try testing.expectEqualStrings("Basic", done.record.default_before);
            try testing.expectEqualStrings("Basic", done.record.startup_before);
            const report = try undo(b.session("/dev/ttys001", 60_000), try restorePlan(b.arena(), done.record), Clock.start(60_000));
            try testing.expectEqual(@as(usize, 0), report.remaining.len);
        },
        else => return error.TestUnexpectedResult,
    }
    const inv = try b.inventory();
    try testing.expectEqualStrings("Basic", inv.default);
    try testing.expectEqualStrings("Basic", inv.startup);
    try testing.expectEqualStrings("Basic", tabProfile(inv, "/dev/ttys001"));
    try testing.expectEqualStrings("Basic", tabProfile(inv, "/dev/ttys002"));
    try testing.expectEqualStrings(domain_before, try b.fake.exportBytes(b.arena()));
}

test "apple live: a second set-up that rolls back leaves a journal whose undo restores the original defaults" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var b = try Bench.open(&.{});
    defer b.deinit();
    const domain_before = try b.fake.exportBytes(b.arena());
    var recorder: Recorder = .{};
    const first = try setUpOk(&b, &recorder);
    try b.setFaults(&.{"switch_fails_once"});
    switch (try setUp(b.session("/dev/ttys002", 60_000), priorOf(first.record), recorder.journal())) {
        .rolled_back => |rolled| try testing.expectEqual(Step.switch_tab, rolled.step),
        else => return error.TestUnexpectedResult,
    }
    const journal = recorder.last.?;
    try testing.expect(!journal.complete);
    try testing.expectEqualStrings("Basic", journal.default_before);
    try testing.expectEqualStrings("Basic", journal.startup_before);
    const report = try undo(b.session("/dev/ttys001", 60_000), try restorePlan(b.arena(), journal), Clock.start(60_000));
    try testing.expectEqual(@as(usize, 0), report.remaining.len);
    const inv = try b.inventory();
    try testing.expectEqualStrings("Basic", inv.default);
    try testing.expectEqualStrings("Basic", inv.startup);
    try testing.expectEqualStrings(domain_before, try b.fake.exportBytes(b.arena()));
}

test "apple live: a copy still referenced by a tab or a default is not deleted" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var b = try Bench.open(&.{});
    defer b.deinit();
    var recorder: Recorder = .{};
    const done = try setUpOk(&b, &recorder);
    try b.setFaults(&.{"switch_fails"});
    const report = try undo(b.session("/dev/ttys001", 60_000), try restorePlan(b.arena(), done.record), Clock.start(60_000));
    try testing.expectEqual(CopyUndo.failed, report.outcomes[0]);
    try testing.expectEqual(@as(usize, 1), report.remaining.len);
    try testing.expect(contains((try b.inventory()).profiles, copy_name));
}

test "apple live: removing a copy restores the original when the recorded default is missing or is the copy itself" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const befores = [_][]const u8{ copy_name, "Gone" };
    for (befores) |before| {
        var b = try Bench.open(&.{});
        defer b.deinit();
        var recorder: Recorder = .{};
        const done = try setUpOk(&b, &recorder);
        var plan = try restorePlan(b.arena(), done.record);
        plan.default_before = before;
        plan.startup_before = before;
        const report = try undo(b.session("/dev/ttys001", 60_000), plan, Clock.start(60_000));
        try testing.expectEqual(CopyUndo.removed, report.outcomes[0]);
        const inv = try b.inventory();
        try testing.expectEqualStrings("Basic", inv.default);
        try testing.expectEqualStrings("Basic", inv.startup);
    }
}

test "apple live: the production limits are the defaults of Options and of a session" {
    const defaults: Options = .{};
    try testing.expectEqual(@as(util_time.Millis, 10_000), defaults.forward_limit_ms);
    try testing.expectEqual(@as(util_time.Millis, 4_000), defaults.rollback_limit_ms);
    try testing.expectEqual(@as(util_time.Millis, 5_000), defaults.call_limit_ms);
    try testing.expectEqualStrings(" (metacodes)", defaults.copy_suffix);
    try testing.expectEqual(false, defaults.switch_other_tabs);
    try testing.expectEqual(@as(util_time.Millis, 10_000), forward_limit_ms);
    try testing.expectEqual(@as(util_time.Millis, 4_000), rollback_limit_ms);
    try testing.expectEqual(@as(util_time.Millis, 5_000), call_limit_ms);
    try testing.expectEqualStrings(" (metacodes)", copy_suffix);
    try testing.expectEqual(false, switch_other_tabs);
    const session: Session = .{ .arena = testing.allocator, .store = .{}, .dir = "", .tty = "" };
    try testing.expectEqual(@as(util_time.Millis, 10_000), session.options.forward_limit_ms);
    try testing.expectEqual(@as(util_time.Millis, 4_000), session.options.rollback_limit_ms);
    try testing.expectEqual(@as(util_time.Millis, 5_000), session.options.call_limit_ms);
    try testing.expectEqualStrings(" (metacodes)", session.options.copy_suffix);
    try testing.expectEqual(false, session.options.switch_other_tabs);
}

fn capSession(b: *Bench) !Session {
    return .{ .arena = b.arena(), .store = try b.fake.hangingStore(b.arena()), .dir = b.fake.dir, .tty = "/dev/ttys001", .options = .{
        .call_limit_ms = 1_000,
        .forward_limit_ms = 60_000,
        .rollback_limit_ms = 30_000,
    } };
}

test "apple live: a small call limit caps openFile itself" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var b = try Bench.open(&.{});
    defer b.deinit();
    const file = try std.fmt.allocPrint(b.arena(), "{s}/import/none.terminal", .{b.fake.root});
    const started = util_time.nowMs();
    try testing.expectError(error.ScriptTimedOut, openFile(try capSession(&b), 60_000, file));
    try testing.expect(util_time.nowMs() - started < 4_000);
    try testing.expect(kit.Fake.exited(try b.fake.hangPid(b.arena())));
}

test "apple live: a small call limit caps switchTab itself" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var b = try Bench.open(&.{});
    defer b.deinit();
    const started = util_time.nowMs();
    try testing.expectError(error.ScriptTimedOut, switchTab(try capSession(&b), "/dev/ttys001", "Basic"));
    try testing.expect(util_time.nowMs() - started < 4_000);
    try testing.expect(kit.Fake.exited(try b.fake.hangPid(b.arena())));
}

test "apple live: a small call limit caps inventory itself" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var b = try Bench.open(&.{});
    defer b.deinit();
    const started = util_time.nowMs();
    try testing.expectError(error.ScriptTimedOut, inventory(try capSession(&b)));
    try testing.expect(util_time.nowMs() - started < 4_000);
    try testing.expect(kit.Fake.exited(try b.fake.hangPid(b.arena())));
}
