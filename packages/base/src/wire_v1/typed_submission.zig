const std = @import("std");

/// One structured attribute. Names are unique within a submission.
pub const Attribute = struct {
    name: []const u8,
    value: []const u8,
};

/// The attributes as one JSON object, in submission order: what
/// `{{attributes}}` renders and what `user_message` echoes.
pub fn writeAttributes(json: *std.json.Stringify, attributes: []const Attribute) std.json.Stringify.Error!void {
    try json.beginObject();
    for (attributes) |attribute| {
        try json.objectField(attribute.name);
        try json.write(attribute.value);
    }
    try json.endObject();
}
