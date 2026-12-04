const std = @import("std");

pub fn add(b: *std.Build, executable: *std.Build.Step.Compile) *std.Build.Step.Run {
    const run = b.addRunArtifact(executable);
    run.setCwd(b.addTempFiles().getDirectory());
    return run;
}
