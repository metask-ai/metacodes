from __future__ import annotations

import os
import re
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
SOURCE_ROOTS = ("src", "apps", "packages")
TEST_BLOCK = re.compile(r'^\s*(?:test\s+(?:"|[A-Za-z_])|(?:pub\s+)?fn\s+test[A-Z]\w*\s*\(|const\s+Test\w*\s*=\s*struct)')
DEFINITION = re.compile(r"\bfn\s+$")

GIT = re.compile(r'"(?![^"]*://)(?:[^"\s]*/)?git(?:\.exe)?(?:"|\s+(?:-|[a-z][a-z-]*\b)[^"]*")')
CONTROLLER_GIT = "packages/base/src/util/controller_git.zig"
GIT_LITERALS = {
    CONTROLLER_GIT: "builds every host Git command line",
    "apps/cli/src/app/terminal_setup/vscode.zig": "a directory name inside the editor's extensions",
    "packages/coding/src/core/command_file_changes.zig": (
        "observes an unsandboxed command; a sandboxed session never runs it "
        "(Options.git_baselines)"
    ),
    "packages/coding/src/core/delivery_cadence.zig": "names the program in a model's command",
    "packages/guard/src/core/shell.zig": "locates Git Bash on Windows",
    "packages/guard/src/permission/bash_parser.zig": "names the program in a model's command",
    "packages/guard/src/permission/bash_readonly.zig": "names the program in a model's command",
    "packages/guard/src/permission/credential_store.zig": "names the program in a model's command",
    "packages/guard/src/permission/hard_to_undo.zig": "names the program in a model's command",
    "packages/guard/src/permission/powershell_readonly.zig": "names the program in a model's command",
}

PROCESS = re.compile(
    r"\b(?:spawnCapture\w*|captureWithSpawnRetry|captureStdout\w*|captureBashCommand|spawnDetached\w*|"
    r"spawnPipes\w*|spawnService|spawnToFiles\w*|runInherit|"
    r"spawnBackground(?:Owned|Watched|Supervised)|spawnSynchronous(?:Owned|Supervised)|spawnMonitorOwned|"
    r"forkExecTeammate\w*|posix_spawn|execve)\s*\(|\b(?:process|pprocess|child_process)\.capture\s*\(|"
    r"\bstd\.process\.(?:spawn|run|execv\w*|replace\w*)\s*\(|\bstd\.c\.fork\s*\(|\bChild\.(?:init|run)\s*\(|\bexecv\w+\s*\("
)
PROCESS_SCOPE = ("packages/", "apps/", "src/")
PROCESS_EXEMPT = ("packages/base/src/platform/", "packages/base/src/util/spawn.zig", "packages/guard/src/tools/common.zig")

FILES = re.compile(
    r"\b(?:pfs|fs)\.(?:open|openZ|openForReading|openReadShared\w*|openWithoutLinks|unlinkPath|renameReplace\w*|renameNoReplace|renameFresh|replaceFile|specialFileAt|statMode|fopen|mkdir|rmdir)\s*\(|"
    r"\bpdir\.open\s*\(|\.dir\.open\s*\(|\breadFileAlloc\s*\(|\bstd\.fs\.(?!path\b|max_path_bytes\b|max_name_bytes\b)\w+|"
    r"\bread_state\.(?:statPath|hashFileContent)\s*\(|\bDir\.cwd\s*\(\s*\)"
)
FILE_SCOPE = ("packages/coding/src/tools/", "packages/coding/src/agents/", "packages/coding/src/skills/render.zig")

WORKTREE_GIT = re.compile(r'&\.\{[^}]*"(?:status|diff|add|apply|checkout|read-tree|stash|merge|reset|clean|commit)"')
IN_SANDBOX = re.compile(r"\.confined\b|\.walk\(|\bworkspaceGit\(|\brunGit\((?:ctx|allocator, \w+\.confinement), |\bexpectGit\(")
WORKTREE_GIT_SCOPE = ("packages/coding/src/", "packages/teamwork/src/")
UNCONFINED_WORKTREE_GIT = {
    "packages/coding/src/agents/isolation.zig": (2, "status of an agent worktree when no sandbox is on; reads a commit the snapshot holds"),
    "packages/coding/src/core/agent_loop.zig": (1, "a directory name in a test helper"),
    "packages/coding/src/core/command_file_changes.zig": (2, "test helper"),
    "packages/coding/src/sandbox/git_confinement.zig": (2, "fills a fresh index from a commit; names the passes the confined call runs"),
    "packages/teamwork/src/merge_back.zig": (6, "compares two trees; makes a new worktree; applies the approved patch to the user's workspace"),
}

NO_SESSION = re.compile(r"GitConfinement\s*\{\s*\}|:\s*GitConfinement\s*=\s*\.\{\s*\}\s*;")

ROUTES = Path("packages/coding/src/tools/sandbox_routes.zig")
ROUTE_LINE = re.compile(r'\.tool = "(\w+)", \.route = \.\{ \.(\w+) = ')


def production_sources(root: Path) -> list[Path]:
    found = []
    for name in SOURCE_ROOTS:
        base = root / name
        for current, dirnames, filenames in os.walk(base):
            here = Path(current).relative_to(root)
            dirnames[:] = [d for d in dirnames if d not in ("tests", "target", ".zig-cache", "zig-out")]
            found.extend(here / f for f in filenames if f.endswith(".zig") and not f.endswith("_test.zig"))
    return sorted(found)


def strip_comment(line: str) -> str:
    inside = False
    index = 0
    while index < len(line):
        char = line[index]
        if inside and char == "\\":
            index += 2
            continue
        if char == '"':
            inside = not inside
        elif not inside and line.startswith("//", index):
            return line[:index]
        index += 1
    return line


def braces(line: str) -> int:
    bare = re.sub(r'"(?:\\.|[^"\\])*"|\'(?:\\.|[^\'\\])*\'', "", line)
    return bare.count("{") - bare.count("}")


def production_lines(text: str) -> list[tuple[int, str]]:
    kept = []
    depth = 0
    in_test = False
    for number, raw in enumerate(text.splitlines(), 1):
        text_line = raw.lstrip()
        line = '"' + text_line[2:].replace('"', "'") + '"' if text_line.startswith("\\\\") else strip_comment(raw)
        if not in_test and depth == 0 and TEST_BLOCK.match(line):
            in_test = True
        if not in_test:
            kept.append((number, line))
        depth += braces(line)
        if in_test and depth <= 0 and line.strip():
            in_test = False
            depth = 0
    return kept


def uses(root: Path, pattern: re.Pattern[str], scope: tuple[str, ...], exempt: tuple[str, ...] = ()) -> dict[str, list[int]]:
    found: dict[str, list[int]] = {}
    for path in production_sources(root):
        name = path.as_posix()
        if not name.startswith(scope) or (exempt and name.startswith(exempt)):
            continue
        for number, line in production_lines((root / path).read_text(encoding="utf-8")):
            for match in pattern.finditer(line):
                if DEFINITION.search(line[: match.start()]):
                    continue
                found.setdefault(name, []).append(number)
    return found


def differences(found: dict[str, list[int]], listed: dict[str, tuple[int, str]], what: str) -> list[str]:
    problems = []
    for name, lines in sorted(found.items()):
        expected = listed.get(name, (0, ""))[0]
        if len(lines) != expected:
            at = ", ".join(str(line) for line in lines)
            problems.append(f"{name}: {len(lines)} {what} (lines {at}), {expected} listed")
    problems.extend(f"{name}: listed, but has none" for name in sorted(listed) if name not in found)
    return problems


def undefined_git(found: dict[str, list[int]], listed: dict[str, str]) -> list[str]:
    problems = [
        f"{name}: a Git command (lines {', '.join(map(str, lines))}) that controller_git.zig did not build"
        for name, lines in sorted(found.items())
        if name not in listed
    ]
    problems.extend(f"{name}: listed, but names no Git command" for name in sorted(listed) if name not in found)
    return problems


PROCESSES = {
    "apps/cli/src/app/install.zig": (5, "host: the user's install command"),
    "apps/cli/src/app/release_fetch.zig": (2, "host: the user's update command downloads a release"),
    "apps/cli/src/app/terminal_setup/apple_terminal.zig": (1, "host: the user's terminal setup command"),
    "apps/cli/src/app/terminal_setup/offer.zig": (3, "host: the user's terminal setup command"),
    "apps/cli/src/app/terminal_setup/setup.zig": (4, "host: the user's terminal setup command"),
    "apps/cli/src/app/uninstall.zig": (1, "host: the user's uninstall command"),
    "apps/cli/src/app/update.zig": (5, "host: the user's update command"),
    "apps/cli/src/app/update_notice.zig": (2, "host: asks for the latest release"),
    "apps/cli/src/teammates.zig": (1, "host: Git makes and removes a teammate's worktree; the interactive interface that calls it has no sandbox"),
    "packages/agentcore/sandbox_admission.zig": (2, "confined: the probe that a sandbox can be built, run inside it"),
    CONTROLLER_GIT: (1, "host: asks git config for names; it starts no repository program"),
    "packages/base/src/util/curl_download.zig": (1, "host: the installer's download"),
    "packages/coding/src/core/check_gate.zig": (1, "host: the user's pinned check"),
    "packages/coding/src/core/command_file_changes.zig": (2, "confined: the listing through filesystem.wrapArgv; Git only for an unsandboxed command"),
    "packages/coding/src/core/host_check.zig": (1, "host: the pinned check of an evaluation host"),
    "packages/coding/src/core/job_registry.zig": (5, "confined by the caller: runs the command line Bash and Monitor wrapped (one use is a test helper)"),
    "packages/coding/src/core/test_integrity.zig": (1, "confined: Git through GitConfinement"),
    "packages/coding/src/kg/autostart.zig": (1, "host: the bundled TinyKG daemon"),
    "packages/coding/src/kg/client.zig": (1, "host: the bundled TinyKG program"),
    "packages/coding/src/kg/kgd/identity.zig": (1, "host: the bundled TinyKG program's version"),
    "packages/coding/src/kg/kgd/install.zig": (1, "host: the bundled TinyKG program creates its store"),
    "packages/coding/src/mcp/transport_stdio.zig": (1, "host: an MCP server the user configured"),
    "packages/coding/src/plugin/process.zig": (2, "host: an installed plugin, its entry point checked by digest"),
    "packages/coding/src/sandbox/filesystem.zig": (3, "confined: starts the filesystem helper in the sandbox"),
    "packages/coding/src/sandbox/git_confinement.zig": (1, "confined: Git that walks or fills a workspace; host: Git on refs, objects and its own index, which starts no repository program"),
    "packages/coding/src/skills/render.zig": (1, "confined: a Skill's command through wrapAsShellString"),
    "packages/coding/src/swarm/teammate_process.zig": (5, "confined: Git through filesystem.wrapGit; host: a teammate process with a sandbox of its own, and removal of its worktree, which starts no repository program and needs the worktree to be the directory that was made"),
    "packages/coding/src/tools/bash.zig": (5, "confined: the command line wrapAsShellString returned"),
    "packages/coding/src/tools/code_map.zig": (1, "refused while the sandbox is on"),
    "packages/coding/src/tools/find_symbol.zig": (1, "refused while the sandbox is on"),
    "packages/coding/src/tools/glob.zig": (2, "confined: filesystem.wrapArgv"),
    "packages/coding/src/tools/grep.zig": (2, "confined: filesystem.wrapArgv"),
    "packages/coding/src/tools/monitor.zig": (2, "confined: the command line wrapAsShellString returned"),
    "packages/coding/src/tools/push_notification.zig": (2, "host: the desktop notification program"),
    "packages/coding/src/tools/web_fetch.zig": (2, "host: curl with a fixed command line"),
    "packages/coding/src/tools/worktree.zig": (1, "confined: Git through filesystem.wrapGit"),
    "packages/coding/src/tools/write.zig": (1, "test helper"),
    "packages/guard/src/formal/project_harness_runtime.zig": (1, "host: the bundled rule kernel"),
    "packages/guard/src/formal/runtime.zig": (1, "host: the bundled rule kernel"),
    "packages/guard/src/permission/hooks.zig": (1, "host: a hook the user configured"),
    "packages/guard/src/sandbox/bwrap.zig": (1, "confined: the probe that bubblewrap works"),
    "packages/guard/src/sandbox/exec.zig": (2, "test helpers"),
    "packages/lsp/src/transport.zig": (1, "host: a language server; no tool asks for one while the sandbox is on"),
    "packages/teamwork/src/drivers/claude_code.zig": (1, "confined: worker.prepare wraps the whole harness"),
    "packages/teamwork/src/reviewer.zig": (1, "confined: the check"),
}

DIRECT_FILES = {
    "packages/coding/src/agents/isolation.zig": (1, "the host's own snapshot repository"),
    "packages/coding/src/agents/preload.zig": (1, "the user's and the project's context files, read by the host"),
    "packages/coding/src/agents/set.zig": (7, "agent definitions, read by the host (five uses are test helpers)"),
    "packages/coding/src/tools/apply_patch.zig": (2, "test helpers"),
    "packages/coding/src/tools/bash.zig": (1, "test helper"),
    "packages/coding/src/tools/bash_output.zig": (1, "test helper"),
    "packages/coding/src/tools/code_map.zig": (1, "refused while the sandbox is on"),
    "packages/coding/src/tools/find_symbol.zig": (2, "refused while the sandbox is on"),
    "packages/coding/src/tools/notebook_edit.zig": (1, "test helper"),
    "packages/coding/src/tools/project_rule_signal.zig": (3, "the project rule gate's own evidence; not returned to the model, links not followed"),
    "packages/coding/src/tools/read.zig": (2, "test helpers"),
    "packages/coding/src/tools/worktree.zig": (1, "existence of the directory path= names"),
    "packages/coding/src/tools/write.zig": (1, "test helper"),
}


class SandboxRoutesDisciplineTest(unittest.TestCase):
    def test_every_host_git_command_is_built_by_controller_git(self) -> None:
        self.assertEqual(undefined_git(uses(ROOT, GIT, ("src/", "apps/", "packages/")), GIT_LITERALS), [])

    def test_the_hosts_git_carries_the_settings_of_its_session(self) -> None:
        self.assertEqual(uses(ROOT, NO_SESSION, ("packages/", "apps/", "src/")), {})

    def test_every_process_start_says_where_it_runs(self) -> None:
        found = uses(ROOT, PROCESS, PROCESS_SCOPE, PROCESS_EXEMPT)
        self.assertEqual(differences(found, PROCESSES, "process starts"), [])

    def test_every_direct_file_access_beside_the_sandbox_is_listed(self) -> None:
        self.assertEqual(differences(uses(ROOT, FILES, FILE_SCOPE), DIRECT_FILES, "direct file accesses"), [])

    def test_files_of_confined_tools_reach_the_sandbox(self) -> None:
        text = (ROOT / ROUTES).read_text(encoding="utf-8")
        routes = dict(ROUTE_LINE.findall(text))
        self.assertGreater(len(routes), 40)
        sources = {
            "Read": "read", "Write": "write", "Edit": "edit", "NotebookEdit": "notebook_edit", "ApplyPatch": "apply_patch",
            "Glob": "glob", "Grep": "grep", "Bash": "bash", "Monitor": "monitor", "EnterWorktree": "worktree", "ExitWorktree": "worktree",
        }
        self.assertEqual({tool for tool, route in routes.items() if route in ("confined", "partly")}, set(sources))
        for tool, source in sources.items():
            body = "\n".join(line for _, line in production_lines((ROOT / f"packages/coding/src/tools/{source}.zig").read_text(encoding="utf-8")))
            self.assertRegex(body, r"\bfilesystem\.(?:open|openRead|openReadForWrite|openForWrite|openForReplace|wrapArgv|wrapGit)\s*\(|\bwrapAsShellString\s*\(", tool)

    def test_git_on_a_workspace_is_confined_or_listed(self) -> None:
        found = self.unconfined(uses_of=ROOT)
        self.assertEqual(differences(found, UNCONFINED_WORKTREE_GIT, "Git commands on a workspace outside the sandbox"), [])

    def unconfined(self, uses_of: Path) -> dict[str, list[int]]:
        found: dict[str, list[int]] = {}
        for path in production_sources(uses_of):
            name = path.as_posix()
            if not name.startswith(WORKTREE_GIT_SCOPE):
                continue
            for number, line in production_lines((uses_of / path).read_text(encoding="utf-8")):
                if WORKTREE_GIT.search(line) and not IN_SANDBOX.search(line):
                    found.setdefault(name, []).append(number)
        return found

    def test_a_workspace_git_command_taken_out_of_the_sandbox_is_found(self) -> None:
        inside = '    _ = try confinement.text(a, .{ .args = &.{ "status", "--porcelain" }, .place = .{ .confined = &.{} } });\n'
        outside = '    _ = try gitOutput(a, dir, &.{ "status", "--porcelain" }, abort);\n'
        for line, expected in ((inside, 0), (outside, 1)):
            with tempfile.TemporaryDirectory() as scratch:
                root = Path(scratch)
                target = root / "packages/coding/src/tools/sample.zig"
                target.parent.mkdir(parents=True)
                target.write_text("fn f() !void {\n" + line + "}\n", encoding="utf-8")
                self.assertEqual(sum(map(len, self.unconfined(root).values())), expected, line)

    def scan(self, body: str, pattern: re.Pattern[str]) -> dict[str, list[int]]:
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            target = root / "packages/coding/src/tools/sample.zig"
            target.parent.mkdir(parents=True)
            target.write_text(body, encoding="utf-8")
            return uses(root, pattern, ("packages/",))

    def test_a_new_git_command_is_found_in_each_form(self) -> None:
        for body in (
            'fn f() void {\n    run(&.{ "/usr/bin/env", "git", "status" });\n}\n',
            'fn f() void {\n    shell("git status --porcelain");\n}\n',
            'test "t" {\n    run("git");\n}\n\nfn f() void {\n    run("git");\n}\n',
            'fn f() void {\n    shell("git -C dir status");\n}\n',
            'fn f() void {\n    shell("git --no-pager status");\n}\n',
            'fn f() void {\n    run("/usr/bin/git");\n}\n',
            'fn f() void {\n    run("git.exe");\n}\n',
            'const script =\n    \\\\git status\n;\n',
        ):
            found = self.scan(body, GIT)
            self.assertEqual(sum(map(len, found.values())), 1, body)
            self.assertEqual(len(undefined_git(found, {})), 1)

    def test_text_that_is_not_a_command_is_not_found(self) -> None:
        for body in (
            'fn f() void {\n    // run "git" here\n    log("not a git repository");\n}\n',
            'const url = "https://example.com/git";\n',
            'test "t" {\n    run("git");\n}\n',
        ):
            self.assertEqual(self.scan(body, GIT), {}, body)

    def test_a_new_process_start_or_file_access_is_a_difference(self) -> None:
        started = self.scan("fn f() !void {\n    _ = try common.spawnCaptureStdout(argv, a);\n}\n", PROCESS)
        self.assertEqual(len(differences(started, {}, "process starts")), 1)
        for call in ("var child = std.process.Child.init(argv, a);", "_ = execvp(file, argv);", "_ = std.process.run(a, io, .{});"):
            self.assertEqual(len(self.scan("fn f() !void {\n    " + call + "\n}\n", PROCESS)), 1, call)
        for call in (
            "const fd = try pfs.openZ(path, .{}, 0);",
            "const fd = pfs.openReadSharedNoFollow(path);",
            'const fd = try @import("platform").fs.openZ(path, .{}, 0);',
            "var it = pdir.open(path) orelse return;",
            "_ = pfs.mkdir(path, 0o755);",
            "_ = pfs.rmdir(path);",
            "const f = try std.fs.openFileAbsolute(path, .{});",
            "const text = readFileAlloc(a, path);",
        ):
            opened = self.scan("fn f() !void {\n    " + call + "\n}\n", FILES)
            self.assertEqual(len(differences(opened, {}, "direct file accesses")), 1, call)
        self.assertEqual(self.scan("fn f() void {\n    var buf: [std.fs.max_path_bytes]u8 = undefined;\n    _ = std.fs.path.basename(p);\n}\n", FILES), {})
        self.assertEqual(self.scan("pub fn spawnCaptureStdout(argv: A) !void {}\n", PROCESS), {})

    def test_a_listed_use_that_is_gone_is_a_difference(self) -> None:
        self.assertEqual(len(differences({}, {"packages/x.zig": (1, "why")}, "process starts")), 1)
        self.assertEqual(len(undefined_git({}, {"packages/x.zig": "why"})), 1)


if __name__ == "__main__":
    unittest.main()
