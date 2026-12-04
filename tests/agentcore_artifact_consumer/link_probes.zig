const std = @import("std");
const LinkInputs = @import("manifest_contract.zig").LinkInputs;

pub const Options = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    name_prefix: []const u8,
    probe_dir: std.Build.LazyPath,
    include_dir: std.Build.LazyPath,
    zig_sdk: *std.Build.Module,
    static_library: std.Build.LazyPath,
    link: LinkInputs,
};

pub const Probes = struct {
    zig: *std.Build.Step.Compile,
    c: *std.Build.Step.Compile,
    cpp: *std.Build.Step.Compile,
    dynamic: *std.Build.Step.Compile,
};

pub fn addLinkProbes(b: *std.Build, options: Options) Probes {
    const zig_module = b.createModule(.{
        .root_source_file = options.probe_dir.path(b, "link_probe.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    zig_module.addImport("metask_agentcore", options.zig_sdk);
    zig_module.addObjectFile(options.static_library);
    applySystemLinkInputs(zig_module, options.link);
    const zig = b.addExecutable(.{ .name = b.fmt("{s}-zig-link-probe", .{options.name_prefix}), .root_module = zig_module });

    var c_probes: [2]*std.Build.Step.Compile = undefined;
    inline for (.{
        .{ "c", "-std=c11" },
        .{ "cpp", "-std=c++17" },
    }, 0..) |language, index| {
        const module = b.createModule(.{ .target = options.target, .optimize = options.optimize });
        module.addCSourceFile(.{
            .file = options.probe_dir.path(b, "link_probe." ++ language[0]),
            .flags = &.{language[1]},
        });
        module.addIncludePath(options.include_dir);
        module.addObjectFile(options.static_library);
        applySystemLinkInputs(module, options.link);
        c_probes[index] = b.addExecutable(.{
            .name = b.fmt("{s}-" ++ language[0] ++ "-link-probe", .{options.name_prefix}),
            .root_module = module,
        });
    }

    const dynamic_module = b.createModule(.{
        .target = options.target,
        .optimize = options.optimize,
        .link_libc = true,
    });
    dynamic_module.addCSourceFile(.{
        .file = options.probe_dir.path(b, "consumer.c"),
        .flags = &.{ "-std=c11", "-DMETASK_AGENTCORE_CONSUMER_DYNAMIC=1" },
    });
    dynamic_module.addIncludePath(options.include_dir);
    if (options.target.result.os.tag == .windows)
        dynamic_module.linkSystemLibrary("ws2_32", .{ .use_pkg_config = .no });
    if (options.target.result.os.tag == .linux)
        dynamic_module.linkSystemLibrary("dl", .{ .use_pkg_config = .no });
    const dynamic = b.addExecutable(.{
        .name = b.fmt("{s}-c-dynamic-consumer", .{options.name_prefix}),
        .root_module = dynamic_module,
    });

    const probes = Probes{ .zig = zig, .c = c_probes[0], .cpp = c_probes[1], .dynamic = dynamic };
    inline for (std.meta.fields(Probes)) |field| {
        _ = @field(probes, field.name).getEmittedBin();
    }
    return probes;
}

pub fn applySystemLinkInputs(module: *std.Build.Module, link: LinkInputs) void {
    module.link_libc = link.requires_c_runtime;
    for (link.system_libraries) |library|
        module.linkSystemLibrary(library, .{ .use_pkg_config = .no });
    for (link.system_frameworks) |framework|
        module.linkFramework(framework, .{});
}
