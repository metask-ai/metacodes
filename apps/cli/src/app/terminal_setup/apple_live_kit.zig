const std = @import("std");
const process = @import("platform").process;
const pfs = @import("platform").fs;
const process_scan = @import("platform").process_scan;
const files = @import("files.zig");
const apple = @import("apple_terminal.zig");

pub const fake_source =
    \\#!/usr/bin/python3 -I
    \\import json
    \\import os
    \\import plistlib
    \\import subprocess
    \\import sys
    \\import time
    \\
    \\DEFAULTS = "/usr/bin/defaults"
    \\UNIT = "\x1f"
    \\ROOT = os.path.dirname(os.path.dirname(os.path.realpath(sys.argv[0])))
    \\STATE = os.path.join(ROOT, "state.json")
    \\CALLS = os.path.join(ROOT, "calls.jsonl")
    \\FAULTS = os.path.join(ROOT, "faults")
    \\KEYS = {"default": "Default Window Settings", "startup": "Startup Window Settings"}
    \\
    \\
    \\class Refused(Exception):
    \\    pass
    \\
    \\
    \\def faults():
    \\    if not os.path.exists(FAULTS):
    \\        return set()
    \\    with open(FAULTS) as handle:
    \\        return set(line.strip() for line in handle if line.strip())
    \\
    \\
    \\def load_state():
    \\    with open(STATE) as handle:
    \\        return json.load(handle)
    \\
    \\
    \\def save_state(state):
    \\    tmp = STATE + ".tmp"
    \\    with open(tmp, "w") as handle:
    \\        json.dump(state, handle)
    \\    os.replace(tmp, STATE)
    \\
    \\
    \\def record(tool, op, args):
    \\    with open(CALLS, "a") as handle:
    \\        handle.write(json.dumps({"tool": tool, "op": op, "args": args}) + "\n")
    \\
    \\
    \\def read_domain(state):
    \\    tmp = os.path.join(ROOT, "domain-read.plist")
    \\    subprocess.run([DEFAULTS, "export", state["domain"], tmp], check=True, capture_output=True)
    \\    with open(tmp, "rb") as handle:
    \\        return plistlib.load(handle)
    \\
    \\
    \\def write_domain(state, data):
    \\    tmp = os.path.join(ROOT, "domain-write.plist")
    \\    with open(tmp, "wb") as handle:
    \\        plistlib.dump(data, handle, fmt=plistlib.FMT_BINARY)
    \\    subprocess.run([DEFAULTS, "import", state["domain"], tmp], check=True, capture_output=True)
    \\
    \\
    \\def inventory(state, data):
    \\    rows = ["default" + UNIT + data.get(KEYS["default"], ""), "startup" + UNIT + data.get(KEYS["startup"], "")]
    \\    front = state.get("front")
    \\    rows.append("front" + UNIT + ("" if front is None else str(front)))
    \\    for name in data.get("Window Settings", {}):
    \\        rows.append("profile" + UNIT + name)
    \\    for tab in state["tabs"]:
    \\        rows.append("tab" + UNIT + str(tab["window"]) + UNIT + tab["tty"] + UNIT + tab["profile"])
    \\    return "\n".join(rows) + "\n"
    \\
    \\
    \\def hang_here():
    \\    with open(os.path.join(ROOT, "hang.pid"), "w") as handle:
    \\        handle.write(str(os.getpid()))
    \\    while True:
    \\        time.sleep(60)
    \\
    \\
    \\def find_tab(state, tty):
    \\    for tab in state["tabs"]:
    \\        if tab["tty"] == tty:
    \\            return tab
    \\    raise Refused("no tab on " + tty)
    \\
    \\
    \\def osascript(argv):
    \\    if len(argv) >= 2 and argv[0] == "-e":
    \\        argv = argv[2:]
    \\    op, rest = argv[0], argv[1:]
    \\    record("osascript", op, rest)
    \\    state = load_state()
    \\    active = faults()
    \\    data = read_domain(state)
    \\    if op == "inventory":
    \\        if "inventory_refuses" in active:
    \\            raise Refused("inventory refused")
    \\        return inventory(state, data)
    \\    if op == "switch":
    \\        if "hang_switch" in active:
    \\            hang_here()
    \\        if "switch_fails" in active:
    \\            raise Refused("switch refused")
    \\        if "switch_fails_once" in active and not state.get("switch_failed_once"):
    \\            state["switch_failed_once"] = True
    \\            save_state(state)
    \\            raise Refused("switch refused once")
    \\        tab = find_tab(state, rest[0])
    \\        if rest[1] not in data["Window Settings"]:
    \\            raise Refused("no settings set " + rest[1])
    \\        tab["profile"] = rest[1]
    \\        save_state(state)
    \\        return "ok"
    \\    if op in ("set-default", "set-startup"):
    \\        if "select_fails" in active:
    \\            raise Refused("select refused")
    \\        if rest[0] not in data["Window Settings"]:
    \\            raise Refused("no settings set " + rest[0])
    \\        if "select_ignored" not in active:
    \\            data[KEYS["default" if op == "set-default" else "startup"]] = rest[0]
    \\            write_domain(state, data)
    \\        return "ok"
    \\    if op == "delete":
    \\        if "delete_fails" in active or rest[0] not in data["Window Settings"]:
    \\            raise Refused("cannot delete " + rest[0])
    \\        del data["Window Settings"][rest[0]]
    \\        write_domain(state, data)
    \\        return "ok"
    \\    if op == "close":
    \\        if "close_fails" in active:
    \\            raise Refused("close failed")
    \\        wid, tty, profile = rest
    \\        here = [tab for tab in state["tabs"] if str(tab["window"]) == wid]
    \\        if len(here) == 1 and here[0]["tty"] == tty and here[0]["profile"] == profile and "close_stays" not in active:
    \\            state["tabs"] = [tab for tab in state["tabs"] if tab is not here[0]]
    \\            if str(state.get("front")) == wid:
    \\                state["front"] = state["tabs"][0]["window"] if state["tabs"] else None
    \\            save_state(state)
    \\            return "closed"
    \\        return "kept"
    \\    if op == "raise":
    \\        state["front"] = int(rest[0])
    \\        save_state(state)
    \\        return "ok"
    \\    raise Refused("unknown operation " + op)
    \\
    \\
    \\def open_terminal(argv):
    \\    path = argv[-1]
    \\    record("open", "open", argv)
    \\    state = load_state()
    \\    active = faults()
    \\    if "import_never" in active:
    \\        return ""
    \\    with open(path, "rb") as handle:
    \\        settings = plistlib.load(handle)
    \\    data = read_domain(state)
    \\    name = settings["name"]
    \\    if name in data["Window Settings"]:
    \\        number = 1
    \\        while "%s %d" % (name, number) in data["Window Settings"]:
    \\            number += 1
    \\        name = "%s %d" % (name, number)
    \\    if "import_renamed" in active:
    \\        name = "Renamed copy"
    \\    settings["name"] = name
    \\    data["Window Settings"][name] = settings
    \\    write_domain(state, data)
    \\    if "import_merges" in active and state.get("front") is not None:
    \\        state["tabs"].append({"window": state["front"], "tty": "/dev/ttys%03d" % state["next_tty"], "profile": name})
    \\        state["next_tty"] += 1
    \\    else:
    \\        window = state["next_window"]
    \\        state["next_window"] += 1
    \\        state["tabs"].append({"window": window, "tty": "/dev/ttys%03d" % state["next_tty"], "profile": name})
    \\        state["next_tty"] += 1
    \\        state["front"] = window
    \\    save_state(state)
    \\    return ""
    \\
    \\
    \\def main():
    \\    try:
    \\        if os.path.basename(sys.argv[0]) == "osascript":
    \\            output = osascript(sys.argv[1:])
    \\        else:
    \\            output = open_terminal(sys.argv[1:])
    \\    except Refused as error:
    \\        sys.stderr.write(str(error) + "\n")
    \\        sys.exit(1)
    \\    sys.stdout.write(output)
    \\
    \\
    \\main()
;

pub const seed_xml =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<plist version="1.0"><dict>
    \\<key>Default Window Settings</key><string>Basic</string>
    \\<key>Startup Window Settings</key><string>Basic</string>
    \\<key>Window Settings</key><dict>
    \\<key>Basic</key><dict><key>name</key><string>Basic</string><key>type</key><string>Window Settings</string><key>columnCount</key><integer>80</integer><key>NSWindow Data</key><data>AAEC</data></dict>
    \\<key>Pro</key><dict><key>name</key><string>Pro</string><key>type</key><string>Window Settings</string></dict>
    \\</dict>
    \\</dict></plist>
;

pub const Fake = struct {
    root: []const u8,
    dir: []const u8,
    domain: []const u8,
    store: apple.Store,
    osascript: []const u8,
    open: []const u8,

    pub fn install(arena: std.mem.Allocator, root: []const u8) !Fake {
        const domain = try std.fmt.allocPrint(arena, "{s}/domain/terminal", .{root});
        const osascript = try std.fmt.allocPrint(arena, "{s}/bin/osascript", .{root});
        const open = try std.fmt.allocPrint(arena, "{s}/bin/open", .{root});
        const dir = try std.fmt.allocPrint(arena, "{s}/state/terminal-setup", .{root});
        try files.writeAtomic(osascript, fake_source, true);
        try files.writeAtomic(open, fake_source, true);
        try chmodExec(arena, osascript);
        try chmodExec(arena, open);
        return .{
            .root = root,
            .dir = dir,
            .domain = domain,
            .store = .{ .domain = domain, .automation = .{ .osascript = osascript, .open = open } },
            .osascript = osascript,
            .open = open,
        };
    }

    pub fn reset(self: Fake, arena: std.mem.Allocator, faults: []const []const u8) !void {
        const seed = try std.fmt.allocPrint(arena, "{s}/seed.plist", .{self.root});
        try files.writeAtomic(seed, seed_xml, true);
        try runTool(arena, &.{ "/usr/bin/defaults", "import", self.domain, seed });
        const state = try std.fmt.allocPrint(arena,
            \\{{"domain": "{s}", "tabs": [{{"window": 1, "tty": "/dev/ttys001", "profile": "Basic"}}, {{"window": 2, "tty": "/dev/ttys002", "profile": "Basic"}}], "front": 1, "next_window": 3, "next_tty": 3}}
        , .{self.domain});
        try files.writeAtomic(try std.fmt.allocPrint(arena, "{s}/state.json", .{self.root}), state, true);
        files.remove(try std.fmt.allocPrint(arena, "{s}/calls.jsonl", .{self.root}));
        files.remove(try std.fmt.allocPrint(arena, "{s}/hang.pid", .{self.root}));
        try self.setFaults(arena, faults);
    }

    pub fn setFaults(self: Fake, arena: std.mem.Allocator, faults: []const []const u8) !void {
        var text: std.ArrayList(u8) = .empty;
        for (faults) |fault| try text.appendSlice(arena, try std.fmt.allocPrint(arena, "{s}\n", .{fault}));
        try files.writeAtomic(try std.fmt.allocPrint(arena, "{s}/faults", .{self.root}), text.items, true);
    }

    pub fn exportBytes(self: Fake, arena: std.mem.Allocator) ![]u8 {
        const out = try std.fmt.allocPrint(arena, "{s}/export-check.plist", .{self.root});
        defer files.remove(out);
        try runTool(arena, &.{ "/usr/bin/defaults", "export", self.domain, out });
        return files.read(arena, out);
    }

    pub fn hangingStore(self: Fake, arena: std.mem.Allocator) !apple.Store {
        const script = try std.fmt.allocPrint(arena, "{s}/bin/hang", .{self.root});
        const body = try std.fmt.allocPrint(arena, "#!/bin/sh\necho $$ > \"{s}/hang.pid\"\nexec sleep 600\n", .{self.root});
        try files.writeAtomic(script, body, true);
        try chmodExec(arena, script);
        return .{ .domain = self.domain, .automation = .{ .osascript = script, .open = script } };
    }

    pub fn hangPid(self: Fake, arena: std.mem.Allocator) !i32 {
        const text = std.mem.trim(u8, try files.read(arena, try std.fmt.allocPrint(arena, "{s}/hang.pid", .{self.root})), " \n\r\t");
        return std.fmt.parseInt(i32, text, 10);
    }

    pub fn exited(pid: i32) bool {
        return !process_scan.alive(@intCast(pid));
    }

    pub fn sawCall(self: Fake, arena: std.mem.Allocator, tool: []const u8, op: []const u8, args: []const []const u8) !bool {
        const text = files.read(arena, try std.fmt.allocPrint(arena, "{s}/calls.jsonl", .{self.root})) catch |err| switch (err) {
            error.NotFound => return false,
            else => return err,
        };
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{});
            if (!std.mem.eql(u8, value.object.get("tool").?.string, tool)) continue;
            if (!std.mem.eql(u8, value.object.get("op").?.string, op)) continue;
            const got = value.object.get("args").?.array.items;
            if (got.len != args.len) continue;
            var same = true;
            for (got, args) |g, want| {
                if (!std.mem.eql(u8, g.string, want)) same = false;
            }
            if (same) return true;
        }
        return false;
    }

    pub fn callsExist(self: Fake, arena: std.mem.Allocator) bool {
        return files.exists(std.fmt.allocPrint(arena, "{s}/calls.jsonl", .{self.root}) catch return false);
    }
};

fn chmodExec(arena: std.mem.Allocator, path: []const u8) !void {
    const z = try arena.dupeZ(u8, path);
    _ = pfs.chmod(z.ptr, 0o755);
}

fn runTool(arena: std.mem.Allocator, argv: []const []const u8) !void {
    const z = try arena.alloc(?[*:0]const u8, argv.len + 1);
    for (argv, 0..) |arg, i| z[i] = (try arena.dupeZ(u8, arg)).ptr;
    z[argv.len] = null;
    const captured = try process.capture(z, arena, .{ .inherit_env = true });
    if (captured.exit_code != 0) return error.ToolFailed;
}
