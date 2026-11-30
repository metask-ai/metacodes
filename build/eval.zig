const std = @import("std");
const root = @import("../build.zig");

const findLake = root.findLake;
const manifest = root.manifest;
const toolchainLake = root.toolchainLake;
const wireLeanKernelTestInputs = root.wireLeanKernelTestInputs;
const wireTinyKgdTestInput = root.wireTinyKgdTestInput;

pub const Inputs = struct {
    target: std.Build.ResolvedTarget,
    exe: *std.Build.Step.Compile,
    debug_exe: *std.Build.Step.Compile,
    eval_python_exe: []const u8,
    eval_test_step: *std.Build.Step,
    bench_test_step: *std.Build.Step,
    bench_smoke_step: *std.Build.Step,
    product_runtime_step: *std.Build.Step,
    project_harness_eval_driver: *std.Build.Step.Compile,
    install_project_harness_eval_driver: *std.Build.Step.InstallArtifact,
    project_harness_lifecycle_driver: *std.Build.Step.Compile,
    install_project_harness_lifecycle_driver: *std.Build.Step.InstallArtifact,
    staged_lean_kernels: root.StagedLeanKernels,
    staged_tinykg: ?root.StagedTinyKg,
    staged_tinykgd: ?root.StagedTinyKgd,
};

pub fn add(b: *std.Build, inputs: Inputs) void {
    const target = inputs.target;
    const exe = inputs.exe;
    const debug_exe = inputs.debug_exe;
    const eval_python_exe = inputs.eval_python_exe;
    const eval_test_step = inputs.eval_test_step;
    const bench_test_step = inputs.bench_test_step;
    const bench_smoke_step = inputs.bench_smoke_step;
    const product_runtime_step = inputs.product_runtime_step;
    const project_harness_eval_driver = inputs.project_harness_eval_driver;
    const install_project_harness_eval_driver = inputs.install_project_harness_eval_driver;
    const project_harness_lifecycle_driver = inputs.project_harness_lifecycle_driver;
    const install_project_harness_lifecycle_driver = inputs.install_project_harness_lifecycle_driver;
    const staged_lean_kernels = inputs.staged_lean_kernels;
    const staged_tinykg = inputs.staged_tinykg;
    const staged_tinykgd = inputs.staged_tinykgd;
    // test:eval —— harness 评估控制面（suite/readiness/rollout/judgement/
    // compare/gate）。Python 合同测试 + 同宿主原生零付费 smoke；不访问真实模型，
    // 默认 test 也执行，避免评估器或 native 接线漂移后继续给出看似可信的分数。
    // The suite runs as shards (scripts/eval/tests/run_shard.py: every N-th
    // module), each with its output captured. As one process inheriting the
    // terminal it ran after every smoke, since the build runner runs such
    // commands one at a time, and it was the longest of them
    // (doc/CI_DESIGN.md §4). Captured, the shards run beside the smokes and
    // each other; the build runner prints a shard's output when it ends.
    const eval_test_shards = 3;
    var eval_test_cmds: [eval_test_shards]*std.Build.Step.Run = undefined;
    for (&eval_test_cmds, 1..) |*slot, shard| {
        const eval_test_cmd = b.addSystemCommand(&.{
            eval_python_exe,
            "scripts/eval/tests/run_shard.py",
            b.fmt("{d}/{d}", .{ shard, eval_test_shards }),
            "-v",
        });
        eval_test_cmd.expectExitCode(0);
        eval_test_step.dependOn(&eval_test_cmd.step);
        slot.* = eval_test_cmd;
    }
    const bench_unit_cmd = b.addSystemCommand(&.{
        eval_python_exe,
        "scripts/eval/tests/run_shard.py",
        "--bench-only",
        "--jobs",
        "4",
        "-v",
    });
    bench_test_step.dependOn(&bench_unit_cmd.step);
    const runtime_tests_can_execute_target =
        target.result.os.tag == @import("builtin").os.tag and
        target.result.cpu.arch == @import("builtin").cpu.arch;
    if (runtime_tests_can_execute_target) {
        const bench_cli_smoke = b.addSystemCommand(&.{ eval_python_exe, "scripts/eval/bench_cli_smoke.py", "--binary" });
        bench_cli_smoke.addArtifactArg(exe);
        eval_test_step.dependOn(&bench_cli_smoke.step);
        product_runtime_step.dependOn(&bench_cli_smoke.step);
        bench_smoke_step.dependOn(&bench_cli_smoke.step);
        if (staged_tinykg) |tinykg| {
            // Native Python cases discover the installed TinyKG by path.  On
            // a clean checkout they must wait for installation; otherwise
            // test discovery races the build and silently turns coverage into
            // machine-state-dependent skips.
            for (eval_test_cmds) |eval_test_cmd| {
                eval_test_cmd.step.dependOn(tinykg.install_step);
                eval_test_cmd.setEnvironmentVariable("METACODES_TEST_TINYKG_BIN", tinykg.installed_path);
                eval_test_cmd.setEnvironmentVariable("METACODES_TEST_TINYKG_SHA256", tinykg.source_sha256);
                if (staged_tinykgd) |daemon| {
                    eval_test_cmd.step.dependOn(daemon.install_step);
                    eval_test_cmd.setEnvironmentVariable("METACODES_TEST_TINYKGD_BIN", daemon.installed_path);
                }
            }
            const arm_smoke = b.addSystemCommand(&.{
                eval_python_exe,
                "scripts/eval/runtime_arm_smoke.py",
                "--binary",
            });
            arm_smoke.addArtifactArg(exe);
            arm_smoke.addArg("--tinykg-binary");
            arm_smoke.addFileArg(tinykg.artifact);
            arm_smoke.addArgs(&.{ "--expected-version", manifest.version });
            wireTinyKgdTestInput(arm_smoke, staged_tinykgd);
            eval_test_step.dependOn(&arm_smoke.step);

            // A session must not keep what it frees: memory growth over a
            // scripted tool session stays below the bytes it sent, and the
            // REPL exits cleanly (paid=0, loopback only). The release binary
            // is what users run; the Debug one adds DebugAllocator's leak and
            // invalid-free checks at exit.
            for ([_]*std.Build.Step.Compile{ exe, debug_exe }) |binary| {
                const session_memory_smoke = b.addSystemCommand(&.{
                    eval_python_exe,
                    "scripts/session_memory_smoke.py",
                    "--binary",
                });
                session_memory_smoke.addArtifactArg(binary);
                product_runtime_step.dependOn(&session_memory_smoke.step);
            }

            // A replay fixture cannot prove that memory adapters cross the
            // real agent-loop/tool/runtime boundary.  Run all three adapters
            // against the native binary and hash-pinned local TinyKG with a
            // deterministic loopback provider (paid=0, external network=0).
            // The native rollout hands the runtime its metadata as an anonymous
            // inherited descriptor: open, unlink, pass the fd number through
            // METACODES_EVAL_METADATA_FD via pass_fds (memory_agent_runtime.py,
            // evaluation_backend.zig). Windows has no pass_fds, refuses to unlink
            // an open file (sharing violation), and the runtime parses a POSIX fd
            // number, so the smoke is POSIX-only until that hand-off gets a
            // Windows handle design (the Python suite marks the same mechanism
            // "anonymous inherited descriptor requires POSIX").
            //
            // The System-One arm runs too (#474): the CLI no longer falls back
            // to a built-in advisor, so an arm that uses one reaches it only
            // through the service its own environment names (the runner's
            // loopback judge), and this is what fails when it stops doing so.
            if (@import("builtin").os.tag != .windows) {
                const memory_runtime_smoke = b.addSystemCommand(&.{
                    eval_python_exe,
                    "scripts/eval/memory_agent_runtime_smoke.py",
                    "--include-jev-arm",
                    "--binary",
                });
                memory_runtime_smoke.addArtifactArg(exe);
                memory_runtime_smoke.addArg("--tinykg-binary");
                memory_runtime_smoke.addFileArg(tinykg.artifact);
                eval_test_step.dependOn(&memory_runtime_smoke.step);

                // Startup/resume over a persistent store: two fresh processes and
                // the state root's local service (`kg install` + `kgd`), which
                // resolves the TinyKG bundle beside the installed executable, so
                // the smoke runs the installed layout. It stops what it starts.
                // Unwired, it rotted for weeks: it kept writing the store the
                // sessions had stopped reading once the service became the path.
                if (staged_tinykgd) |daemon| {
                    const process_resume_smoke = b.addSystemCommand(&.{ "bash", "tests/e2e/process_dag_resume_smoke.sh" });
                    process_resume_smoke.step.dependOn(b.getInstallStep());
                    process_resume_smoke.step.dependOn(tinykg.install_step);
                    process_resume_smoke.step.dependOn(daemon.install_step);
                    process_resume_smoke.setEnvironmentVariable("METACODES_PROCESS_E2E_BIN", b.getInstallPath(.bin, exe.out_filename));
                    product_runtime_step.dependOn(&process_resume_smoke.step);

                    // Chained attempts carry memory (scripts/eval/chained_runner.py):
                    // the real E2E harness, TinyKG daemon, store export/import and
                    // budget journal, with a loopback provider (paid=0). A lesson
                    // the treatment writes in attempt 1 must reach attempt 2's
                    // request, and must not without the chain's fixed TinyKG
                    // domain. bash harness + POSIX flock journal: POSIX only.
                    const chained_memory_smoke = b.addSystemCommand(&.{
                        eval_python_exe,
                        "scripts/eval/chained_memory_smoke.py",
                        "--binary",
                    });
                    chained_memory_smoke.addArtifactArg(exe);
                    chained_memory_smoke.addArg("--tinykg-binary");
                    chained_memory_smoke.addFileArg(tinykg.artifact);
                    chained_memory_smoke.addArg("--tinykgd-binary");
                    chained_memory_smoke.addFileArg(daemon.artifact);
                    eval_test_step.dependOn(&chained_memory_smoke.step);
                }
            }
        }
        // The native REPL smoke (scripts/eval/tests/test_native_runtime.py)
        // drives the installed product against a loopback provider; it hands
        // the evaluation metadata over inherited descriptors (pass_fds), so
        // it is POSIX-only like the memory runtime smoke.
        if (@import("builtin").os.tag != .windows) for (eval_test_cmds) |eval_test_cmd| {
            eval_test_cmd.step.dependOn(b.getInstallStep());
            eval_test_cmd.setEnvironmentVariable("METACODES_NATIVE_E2E_BIN", b.getInstallPath(.bin, exe.out_filename));
        };
        // The daemon HTTP surface end to end: the installed product's `serve`
        // and `serve --sessions 2 --uds` against a loopback mock provider
        // (paid=0, external network=0, kernel-picked ports, TinyKG autostart
        // off): /health, bearer token, bind address, the non-loopback
        // refusal, routing, UDS, SIGINT shutdown. Unwired, both scripts rotted
        // (fixed ports, a `/mode plan` that no longer exists). POSIX only:
        // they are bash, use curl and Unix-domain sockets, and send SIGINT.
        if (@import("builtin").os.tag != .windows) {
            for ([_][]const u8{ "tests/e2e/daemon_serve_e2e.sh", "tests/e2e/daemon_serve_multi_e2e.sh" }) |script| {
                const daemon_e2e = b.addSystemCommand(&.{ "bash", script });
                daemon_e2e.step.dependOn(b.getInstallStep());
                daemon_e2e.setEnvironmentVariable("METACODES_DAEMON_E2E_BIN", b.getInstallPath(.bin, exe.out_filename));
                product_runtime_step.dependOn(&daemon_e2e.step);
            }
        }
        // The capability exchange (doc/WIRE_PROTOCOL.md §2) end to end: the
        // installed `serve` against the same loopback mock provider, with the
        // script as the second-process frontend that declares what it renders
        // and checks what it is then asked. Python and HTTP only, so every host.
        {
            const caps_e2e = b.addSystemCommand(&.{
                if (@import("builtin").os.tag == .windows) "python" else "python3",
                "tests/e2e/frontend_capabilities_e2e.py",
            });
            caps_e2e.step.dependOn(b.getInstallStep());
            caps_e2e.setEnvironmentVariable("METACODES_DAEMON_E2E_BIN", b.getInstallPath(.bin, exe.out_filename));
            product_runtime_step.dependOn(&caps_e2e.step);
        }
        // What plain `-p` says when a Run fails (#417): real exit code, stdout
        // and stderr against a loopback mock on all four wires.
        {
            const stop_notice_e2e = b.addSystemCommand(&.{
                if (@import("builtin").os.tag == .windows) "python" else "python3",
                "tests/e2e/headless_stop_notice_e2e.py",
            });
            stop_notice_e2e.step.dependOn(b.getInstallStep());
            stop_notice_e2e.setEnvironmentVariable("METACODES_DAEMON_E2E_BIN", b.getInstallPath(.bin, exe.out_filename));
            product_runtime_step.dependOn(&stop_notice_e2e.step);
        }
        // The native project-Harness suites (E3 runtime and templates, the
        // E2 evolution lifecycle, the calibration matrix) run the installed
        // product, both zero-provider drivers, the project kernel and the
        // toolchain's own lake against loopback providers. Unwired, they
        // skipped everywhere while the driver, a replay case and both
        // analyzers drifted from the product for weeks. POSIX only, like the
        // memory runtime smoke above: their fixtures use POSIX paths and modes.
        // On Linux the rule builder isolates Lean in bubblewrap, so a host
        // without bwrap leaves them to skip; CI installs it.
        const rule_sandbox_available = switch (@import("builtin").os.tag) {
            .windows => false,
            .linux => if (b.findProgram(&.{"bwrap"}, &.{})) |_| true else |_| false,
            else => true,
        };
        if (rule_sandbox_available) if (staged_lean_kernels.project != null) for (eval_test_cmds) |eval_test_cmd| {
            wireLeanKernelTestInputs(eval_test_cmd, staged_lean_kernels);
            // The installed layout, not the cached artifact: the runner
            // resolves rg and the kernels beside the executable.
            eval_test_cmd.step.dependOn(b.getInstallStep());
            eval_test_cmd.step.dependOn(&install_project_harness_eval_driver.step);
            eval_test_cmd.step.dependOn(&install_project_harness_lifecycle_driver.step);
            eval_test_cmd.setEnvironmentVariable(
                "METACODES_TEST_PROJECT_HARNESS_PRODUCTION_BIN",
                b.getInstallPath(.bin, exe.out_filename),
            );
            eval_test_cmd.setEnvironmentVariable(
                "METACODES_TEST_PROJECT_HARNESS_DRIVER",
                b.getInstallPath(.bin, project_harness_eval_driver.out_filename),
            );
            eval_test_cmd.setEnvironmentVariable(
                "METACODES_TEST_PROJECT_HARNESS_LIFECYCLE_DRIVER",
                b.getInstallPath(.bin, project_harness_lifecycle_driver.out_filename),
            );
            // A staged project kernel means a lake built control-plane/lean,
            // so the compiled SDK is there: its absence is a failure, not a
            // reason to skip. With -Dlean-kernels=on and no toolchain the
            // kernel is a failing step this run already depends on.
            if (findLake(b)) |lake|
                eval_test_cmd.setEnvironmentVariable("METACODES_TEST_PROJECT_LAKE_PATH", toolchainLake(b, lake) orelse lake);
            eval_test_cmd.setEnvironmentVariable("METACODES_TEST_REQUIRE_LEAN_SDK", "1");
        };
    }
}
