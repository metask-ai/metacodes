const std = @import("std");
const names = @import("cc").permission_names;
const kernel = @import("metacodes-internal").permission.mode;

test "shared permission names match the kernel parsers and canonical names" {
    const a = std.testing.allocator;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "tests/contract/abi/permission_modes.tsv", a, .limited(64 * 1024));
    defer a.free(bytes);
    var lines = std.mem.tokenizeAny(u8, bytes, "\r\n");
    _ = lines.next().?;
    while (lines.next()) |line| {
        var columns = std.mem.splitScalar(u8, line, '\t');
        const name = columns.next().?;
        _ = columns.next().?;
        _ = columns.next().?;
        _ = columns.next().?;
        const canonical_name = columns.next().?;
        try std.testing.expectEqual(kernel.parseName(name), names.parseName(name));
        try std.testing.expectEqual(kernel.parseStrict(name), names.parseStrict(name));
        try std.testing.expectEqual(kernel.parse(name), names.parse(name));
        if (kernel.parseName(name)) |mode| {
            try std.testing.expectEqualStrings(canonical_name, names.canonicalName(mode));
            try std.testing.expectEqual(mode, kernel.parseName(names.canonicalName(mode)).?);
        }
    }
    inline for (std.meta.fields(kernel.Mode)) |field| {
        const mode: kernel.Mode = @enumFromInt(field.value);
        try std.testing.expectEqual(kernel.canonical(mode), kernel.parseName(names.canonicalName(mode)).?);
    }
}
