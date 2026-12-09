const std = @import("std");

var inner_vtable: ?*const std.Io.VTable = null;
var serialized_vtable: std.Io.VTable = undefined;
var spawn_lock: std.Io.Mutex = .init;

pub fn serialized(io: std.Io) std.Io {
    if (isSerialized(io)) return io;
    if (inner_vtable) |installed| {
        std.debug.assert(installed == io.vtable);
    } else {
        serialized_vtable = io.vtable.*;
        serialized_vtable.processSpawn = processSpawn;
        serialized_vtable.processSpawnPath = processSpawnPath;
        inner_vtable = io.vtable;
    }
    return .{ .userdata = io.userdata, .vtable = &serialized_vtable };
}

pub fn isSerialized(io: std.Io) bool {
    return inner_vtable != null and io.vtable == &serialized_vtable;
}

fn processSpawn(userdata: ?*anyopaque, options: std.process.SpawnOptions) std.process.SpawnError!std.process.Child {
    const inner: std.Io = .{ .userdata = userdata, .vtable = inner_vtable.? };
    spawn_lock.lockUncancelable(inner);
    defer spawn_lock.unlock(inner);
    return inner.vtable.processSpawn(userdata, options);
}

fn processSpawnPath(userdata: ?*anyopaque, dir: std.Io.Dir, options: std.process.SpawnOptions) std.process.SpawnError!std.process.Child {
    const inner: std.Io = .{ .userdata = userdata, .vtable = inner_vtable.? };
    spawn_lock.lockUncancelable(inner);
    defer spawn_lock.unlock(inner);
    return inner.vtable.processSpawnPath(userdata, dir, options);
}
