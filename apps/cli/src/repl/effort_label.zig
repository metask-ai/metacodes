pub fn label(vocabulary: anytype, effort: anytype) []const u8 {
    return switch (vocabulary) {
        .on_off => if (effort.active()) "on" else "off",
        .max => if (effort == .xhigh) "max" else effort.name(),
        .neutral => effort.name(),
    };
}
