const std = @import("std");
const root = @import("../build.zig");
const spawn_serial = @import("spawn_serial.zig");

const addRecordedTest = root.addRecordedTest;
const addTestRunArtifact = root.addTestRunArtifact;
const packageIndex = root.packageIndex;
const packageModules = root.packageModules;

pub const Inputs = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    units_test_step: *std.Build.Step,
    cli_test_step: *std.Build.Step,
};

pub const Outputs = struct {
    io_threaded_test_cmd: *std.Build.Step.Run,
    thread_stack_test_cmd: *std.Build.Step.Run,
    terminal_io_test_cmd: *std.Build.Step.Run,
    builtin_egress_test_cmd: *std.Build.Step.Run,
    terminal_automation_test_cmd: *std.Build.Step.Run,
    http_answer_test_cmd: *std.Build.Step.Run,
    keep_server_open_test_cmd: *std.Build.Step.Run,
    project_rules_gate_test_cmd: *std.Build.Step.Run,
    sandbox_routes_test_cmd: *std.Build.Step.Run,
    bench_consumer_contract_test_cmd: *std.Build.Step.Run,
    model_name_test_cmd: *std.Build.Step.Run,
    test_ids_check_cmd: *std.Build.Step.Run,
    exit_console_restore_test_cmd: *std.Build.Step.Run,
    windows_path_env_test_cmd: *std.Build.Step.Run,
    tui_l10n_test_cmd: *std.Build.Step.Run,
};

pub fn add(b: *std.Build, inputs: Inputs) Outputs {
    const target = inputs.target;
    const optimize = inputs.optimize;
    const units_test_step = inputs.units_test_step;
    const cli_test_step = inputs.cli_test_step;
    // Every std.Io.Threaded goes through platform.signal.threadedIo (SIGPIPE
    // must stay ignored; see packages/base/src/platform/signal.zig).
    const io_threaded_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_io_threaded_discipline",
        "-v",
    });
    const io_threaded_test_step = b.step("test:io-threaded", "Test that std.Io.Threaded is created only through platform.signal.threadedIo");
    io_threaded_test_step.dependOn(&io_threaded_test_cmd.step);
    units_test_step.dependOn(&io_threaded_test_cmd.step);
    // Production threads state their stack through platform.thread.spawn: std's
    // 16 MiB default is a 16 MiB commit per thread on Windows (#503).
    const thread_stack_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_thread_stack_discipline",
        "-v",
    });
    const thread_stack_test_step = b.step("test:thread-stack", "Test that production threads spawn through platform.thread.spawn with a stated stack");
    thread_stack_test_step.dependOn(&thread_stack_test_cmd.step);
    units_test_step.dependOn(&thread_stack_test_cmd.step);
    // The permission prompt's terminal read retries EINTR and its terminal
    // writes go through pfs.writeAll (#340).
    const terminal_io_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_terminal_io_discipline",
        "-v",
    });
    const terminal_io_test_step = b.step("test:terminal-io", "Test that the permission prompt's terminal reads retry EINTR and writes go through pfs.writeAll");
    terminal_io_test_step.dependOn(&terminal_io_test_cmd.step);
    units_test_step.dependOn(&terminal_io_test_cmd.step);
    // No built-in destination that is on by default is cleartext to a public
    // host (#474): the product's `http://` literals name loopback only, except
    // the Jev default no host takes, and the CLI's decision stays off.
    const builtin_egress_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_builtin_egress_discipline",
        "-v",
    });
    const builtin_egress_test_step = b.step("test:builtin-egress", "Test that no default-on built-in destination is cleartext to a public host");
    builtin_egress_test_step.dependOn(&builtin_egress_test_cmd.step);
    units_test_step.dependOn(&builtin_egress_test_cmd.step);
    const terminal_automation_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_terminal_automation_discipline",
        "-v",
    });
    const terminal_automation_test_step = b.step("test:terminal-automation", "Test that no test names the real Terminal automation programs (/usr/bin/osascript, /usr/bin/open)");
    terminal_automation_test_step.dependOn(&terminal_automation_test_cmd.step);
    units_test_step.dependOn(&terminal_automation_test_cmd.step);
    const http_answer_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_http_answer_discipline",
        "-v",
    });
    const http_answer_test_step = b.step("test:http-answer", "Test that every HTTP response head and body in src is read through api/http_connection");
    http_answer_test_step.dependOn(&http_answer_test_cmd.step);
    units_test_step.dependOn(&http_answer_test_cmd.step);
    const keep_server_open_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_keep_server_open_discipline",
        "-v",
    });
    const keep_server_open_test_step = b.step("test:keep-server-open", "Test that every request in src that closes its own connection asks the server to keep it open");
    keep_server_open_test_step.dependOn(&keep_server_open_test_cmd.step);
    units_test_step.dependOn(&keep_server_open_test_cmd.step);
    const project_rules_gate_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_project_rules_gate_discipline",
        "-v",
    });
    const project_rules_gate_test_step = b.step("test:project-rules-gate", "Test that every child agent loop runs under the parent Run's project rule gate and every TUI Run asks for it");
    project_rules_gate_test_step.dependOn(&project_rules_gate_test_cmd.step);
    units_test_step.dependOn(&project_rules_gate_test_cmd.step);
    const sandbox_routes_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_sandbox_routes_discipline",
        "-v",
    });
    const sandbox_routes_test_step = b.step("test:sandbox-routes", "Test that host Git commands, process starts and direct file accesses are listed with where they run while the sandbox is on");
    sandbox_routes_test_step.dependOn(&sandbox_routes_test_cmd.step);
    units_test_step.dependOn(&sandbox_routes_test_cmd.step);
    const bench_consumer_contract_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_bench_consumer_contract",
        "-v",
    });
    const bench_consumer_contract_test_step = b.step("test:bench-consumer-contract", "Test that runner flags, preview features, and event schemas satisfy the standalone metacodes-bench consumer contract");
    bench_consumer_contract_test_step.dependOn(&bench_consumer_contract_test_cmd.step);
    units_test_step.dependOn(&bench_consumer_contract_test_cmd.step);
    const model_name_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/model_name_sources.zig"),
        .target = target,
        .optimize = optimize,
    });
    model_name_test_mod.addImport("metacodes-base", packageModules(b, false)[packageIndex("base")]);
    const model_name_test_cmd = addTestRunArtifact(b, addRecordedTest(b, .{
        .name = "model-name-sources",
        .root_module = model_name_test_mod,
    }));
    model_name_test_cmd.setCwd(b.path("."));
    const model_name_test_step = b.step("test:model-name", "Test that model routing sources match model names through api/model_name");
    model_name_test_step.dependOn(&model_name_test_cmd.step);
    units_test_step.dependOn(&model_name_test_cmd.step);
    const gate_manifest_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_gate_manifest",
        "-v",
    });
    const gate_manifest_test_step = b.step("test:gate-manifest", "Test the AGENTS.md and CI gate manifest");
    gate_manifest_test_step.dependOn(&gate_manifest_test_cmd.step);
    units_test_step.dependOn(&gate_manifest_test_cmd.step);
    const test_id_fixture = addRecordedTest(b, .{
        .name = "test-id-fixture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("scripts/test_id_fixture.zig"),
            .target = b.graph.host,
        }),
    });
    const test_id_fixture_run = addTestRunArtifact(b, test_id_fixture);
    const test_id_fixture_records = test_id_fixture_run.addPrefixedOutputDirectoryArg("--test-ids-dir=", "test-ids");
    const test_id_fixture_check = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "scripts/test_ids.py",
        "collect",
        "--raw",
    });
    test_id_fixture_check.addDirectoryArg(test_id_fixture_records);
    test_id_fixture_check.expectStdOutEqual(
        "zig:<unnamed>\tscripts.test_id_fixture\tpass\t1\n" ++
            "zig:passes\tscripts.test_id_fixture\tpass\t1\n" ++
            "zig:skips\tscripts.test_id_fixture\tskip\t1\n",
    );
    units_test_step.dependOn(&test_id_fixture_check.step);
    const test_id_fixture_trace = test_id_fixture_run.addPrefixedOutputDirectoryArg("--trace-dir=", "trace");
    const test_id_fixture_trace_check = b.addCheckFile(test_id_fixture_trace.path(b, "test-id-fixture.log"), .{
        .expected_matches = &.{
            "server starting\t\nwaiting for command\t\nsending metadata\t\n",
            "sending test_started\ttest_id_fixture.test.passes\nstarted\ttest_id_fixture.test.passes\npass\ttest_id_fixture.test.passes\nwaiting for command\t\n",
            "skip\ttest_id_fixture.test.skips\n",
            "exit requested\t\nexiting\t\n",
        },
    });
    units_test_step.dependOn(&test_id_fixture_trace_check.step);
    const spawn_serial_child = b.addExecutable(.{
        .name = "spawn-serial-child",
        .root_module = b.createModule(.{
            .root_source_file = b.path("build/spawn_serial_child.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    const spawn_serial_fixture = b.addOptions();
    spawn_serial_fixture.addOptionPath("child", spawn_serial_child.getEmittedBin());
    const spawn_serial_mod = b.createModule(.{
        .root_source_file = b.path("build/spawn_serial_test.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    spawn_serial_mod.addOptions("spawn_serial_fixture", spawn_serial_fixture);
    const spawn_serial_unit = addRecordedTest(b, .{ .name = "spawn-serial-unit", .root_module = spawn_serial_mod });
    const spawn_serial_wired = b.allocator.create(std.Build.Step) catch @panic("OOM");
    spawn_serial_wired.* = .init(.{
        .id = .custom,
        .name = "check that the build serializes its child process spawns",
        .owner = b,
        .makeFn = checkSpawnsSerialized,
    });
    const spawn_serial_step = b.step("test:spawn-serial", "Test that no child process of the build inherits another one's pipe");
    spawn_serial_step.dependOn(&addTestRunArtifact(b, spawn_serial_unit).step);
    spawn_serial_step.dependOn(spawn_serial_wired);
    units_test_step.dependOn(spawn_serial_step);
    const git_env_unit = addRecordedTest(b, .{
        .name = "test-git-env-unit",
        .root_module = b.createModule(.{
            .root_source_file = b.path("build/test_git_env.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    const git_env_step = b.step("test:git-env", "Test stripping external Git repository and shim variables from test runs");
    git_env_step.dependOn(&addTestRunArtifact(b, git_env_unit).step);
    units_test_step.dependOn(git_env_step);
    const test_ids_check_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "scripts/test_ids.py",
        "check",
    });
    const test_ids_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_test_ids",
        "-v",
    });
    const test_ids_test_step = b.step("test:test-ids", "Test the executed-test ID lists and their base comparison");
    test_ids_test_step.dependOn(&test_ids_test_cmd.step);
    test_ids_test_step.dependOn(&test_id_fixture_check.step);
    test_ids_test_step.dependOn(&test_id_fixture_trace_check.step);
    units_test_step.dependOn(&test_ids_test_cmd.step);
    const ci_evidence_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_ci_evidence",
        "scripts.tests.test_premerge_check",
        "-v",
    });
    const ci_evidence_test_step = b.step("test:ci-evidence", "Test CI evidence and the pre-merge check");
    ci_evidence_test_step.dependOn(&ci_evidence_test_cmd.step);
    units_test_step.dependOn(&ci_evidence_test_cmd.step);
    const release_cut_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_release_cut",
        "-v",
    });
    const release_cut_test_step = b.step("test:release-cut", "Test the release cut / reopen rules and the version-state gate");
    release_cut_test_step.dependOn(&release_cut_test_cmd.step);
    units_test_step.dependOn(&release_cut_test_cmd.step);
    const npm_publish_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_npm_publish",
        "-v",
    });
    const npm_publish_test_step = b.step("test:npm-publish", "Test staging and publishing the npm packages");
    npm_publish_test_step.dependOn(&npm_publish_test_cmd.step);
    units_test_step.dependOn(&npm_publish_test_cmd.step);
    const cdn_publish_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_cdn_publish",
        "-v",
    });
    const cdn_publish_test_step = b.step("test:cdn-publish", "Test staging and publishing the CDN bundle against loopback stand-ins");
    cdn_publish_test_step.dependOn(&cdn_publish_test_cmd.step);
    units_test_step.dependOn(&cdn_publish_test_cmd.step);
    // The rule-control sensors read source text, so moving the code a sensor
    // reads turns its rule red without failing any product test. Only the
    // dispatch-only rule-control workflow ran them, and three drifted
    // unnoticed. The suite observes every rule on the checked-in tree, which
    // fails the drift in the change that causes it; the Lean decision and
    // replayed feedback stay in `rule-check`.
    const rule_control_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_rule_control",
        "-v",
    });
    const rule_control_test_step = b.step("test:rule-control", "Test the rule-control sensors on fixtures and on the checked-in tree");
    rule_control_test_step.dependOn(&rule_control_test_cmd.step);
    cli_test_step.dependOn(&rule_control_test_cmd.step);
    const exit_console_restore_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_exit_console_restore_discipline",
        "-v",
    });
    const exit_console_restore_test_step = b.step("test:exit-console-restore", "Test that every exit after the console code page switch restores it first");
    exit_console_restore_test_step.dependOn(&exit_console_restore_test_cmd.step);
    units_test_step.dependOn(&exit_console_restore_test_cmd.step);
    const windows_path_env_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_windows_path_env_discipline",
        "-v",
    });
    const windows_path_env_test_step = b.step("test:windows-path-env", "Test that path environment variables are read through platform.paths");
    windows_path_env_test_step.dependOn(&windows_path_env_test_cmd.step);
    units_test_step.dependOn(&windows_path_env_test_cmd.step);
    const tui_l10n_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_tui_l10n_discipline",
        "-v",
    });
    const tui_l10n_test_step = b.step("test:tui-l10n", "Test that the terminal interface's message tables agree and moved text stays in them");
    tui_l10n_test_step.dependOn(&tui_l10n_test_cmd.step);
    units_test_step.dependOn(&tui_l10n_test_cmd.step);
    const install_ps1_json_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_install_ps1_json_encoding",
        "-v",
    });
    const install_ps1_json_test_step = b.step("test:install-ps1-json", "Test that install.ps1 reads its JSON files as UTF-8");
    install_ps1_json_test_step.dependOn(&install_ps1_json_test_cmd.step);
    units_test_step.dependOn(&install_ps1_json_test_cmd.step);
    return .{
        .io_threaded_test_cmd = io_threaded_test_cmd,
        .thread_stack_test_cmd = thread_stack_test_cmd,
        .terminal_io_test_cmd = terminal_io_test_cmd,
        .builtin_egress_test_cmd = builtin_egress_test_cmd,
        .terminal_automation_test_cmd = terminal_automation_test_cmd,
        .http_answer_test_cmd = http_answer_test_cmd,
        .keep_server_open_test_cmd = keep_server_open_test_cmd,
        .project_rules_gate_test_cmd = project_rules_gate_test_cmd,
        .sandbox_routes_test_cmd = sandbox_routes_test_cmd,
        .bench_consumer_contract_test_cmd = bench_consumer_contract_test_cmd,
        .model_name_test_cmd = model_name_test_cmd,
        .test_ids_check_cmd = test_ids_check_cmd,
        .exit_console_restore_test_cmd = exit_console_restore_test_cmd,
        .windows_path_env_test_cmd = windows_path_env_test_cmd,
        .tui_l10n_test_cmd = tui_l10n_test_cmd,
    };
}

fn checkSpawnsSerialized(step: *std.Build.Step, options: std.Build.Step.MakeOptions) anyerror!void {
    _ = options;
    if (!spawn_serial.isSerialized(step.owner.graph.io)) {
        return step.fail("b.graph.io spawns child processes without build/spawn_serial.zig", .{});
    }
}
