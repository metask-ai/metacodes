const std = @import("std");
const root = @import("../build.zig");

pub const Inputs = struct {
    release_docs_step: *std.Build.Step,
    units_test_step: *std.Build.Step,
};

pub const Outputs = struct {
    doc_check_step: *std.Build.Step,
};

pub fn add(b: *std.Build, inputs: Inputs) Outputs {
    const release_docs_step = inputs.release_docs_step;
    const units_test_step = inputs.units_test_step;
    const doc_check_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "scripts/check_doc_links.py",
    });
    const doc_facts_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "scripts/check_doc_facts.py",
    });
    // A version without `-dev` is legal only on its tagged commit or on a
    // `release/<version>` head: closes the window between a release PR merging
    // and the reopen PR (doc/RELEASE_AUTOMATION_DESIGN.md stage D).
    const version_state_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "scripts/check_version_state.py",
    });
    const doc_check_step = b.step("doc:check", "Check documentation links, facts and the version state");
    doc_check_step.dependOn(&doc_check_cmd.step);
    doc_check_step.dependOn(&doc_facts_cmd.step);
    doc_check_step.dependOn(&version_state_cmd.step);
    const doc_references_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "scripts/eval/plugin_release_gate.py",
        "--validate-only",
    });
    const doc_references_step = b.step("doc:references", "Validate protocol paths and pins without running the product or providers");
    doc_references_step.dependOn(&doc_references_cmd.step);
    doc_check_step.dependOn(doc_references_step);
    const release_docs_sources_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "scripts/check_release_docs.py",
    });
    doc_check_step.dependOn(&release_docs_sources_cmd.step);
    const notices_cmd = b.addSystemCommand(&.{ if (@import("builtin").os.tag == .windows) "python" else "python3", "scripts/gen_third_party_notices.py", "--check" });
    const notices_step = b.step("release:notices", "Check generated third-party notices");
    notices_step.dependOn(&notices_cmd.step);
    doc_check_step.dependOn(notices_step);
    const release_docs_check_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "scripts/check_release_docs.py",
        "--prefix",
        b.getInstallPath(.prefix, ""),
    });
    release_docs_check_cmd.step.dependOn(release_docs_step);
    release_docs_check_cmd.step.dependOn(notices_step);
    const release_docs_check_step = b.step("release:docs:check", "Stage and verify only release documents, licences and generated notices");
    release_docs_check_step.dependOn(&release_docs_check_cmd.step);
    const release_docs_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_check_release_docs",
        "-v",
    });
    units_test_step.dependOn(&release_docs_test_cmd.step);
    const doc_facts_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_check_doc_facts",
        "-v",
    });
    const doc_facts_test_step = b.step("test:doc-facts", "Test documentation fact checks");
    doc_facts_test_step.dependOn(&doc_facts_test_cmd.step);
    units_test_step.dependOn(&doc_facts_test_cmd.step);
    return .{
        .doc_check_step = doc_check_step,
    };
}
