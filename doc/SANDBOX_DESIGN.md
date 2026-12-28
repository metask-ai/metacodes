# Agent sandbox execution boundaries

The controller (AgentLoop, model connection, permissions, budget and audit)
stays on the host. Native metacodes tools execute filesystem operations and
commands through a sandbox executor. External harness workers run as a whole
process tree inside the same platform boundary.

```text
host controller
  +-- metacodes worker
  |     +-- Read / Write / Edit / ApplyPatch -> confined filesystem helper
  |     +-- Glob / Grep / worktree Git -> confined command
  |     +-- Bash -> confined command and its children
  +-- external harness -> confined harness and its children
```

## Platform backends

On Linux, bubblewrap builds the filesystem/namespace view; seccomp restricts
system calls inside that view. Writable mounts reopen the workspace,
explicit additional directories and temporary directories over a read-only
root. Read and write denials are applied over those grants. Seccomp prevents
the blocked syscall families from being recovered through a subprocess or
a new executable. The Linux filter is installed in the confined child, never
on the controller thread. macOS uses a generated Seatbelt profile for the
same execution boundaries.

The Seatbelt profile is passed to `sandbox-exec` as an argument, and no profile
file is written. macOS accepts about 60 KB of paths in one; when `denyRead`,
`denyWrite` and `allowWrite` name more, the call does not run and its error
says so.

The reviewed Linux syscall ABIs are x86_64 and aarch64. A mismatched audit
architecture or x32 ABI cannot enter the native allow path. The filter blocks
io_uring, cross-process memory/ptrace access, namespace/mount manipulation and
other privileged kernel interfaces. Shared networking permits ordinary IPv4
and IPv6 sockets, not named Unix sockets or VM sockets. Connected Unix
stream/seqpacket socketpairs remain available for descendants and inherited
helper IPC; datagram pairs cannot be used to retarget a host Unix listener.
The BPF program travels over an anonymous pipe to bubblewrap's `--seccomp`
descriptor, with no mutable filter file or parent-owned fd to survive a
background launch. This is syscall hardening, not a container or VM boundary.

Sandbox configuration is not a permission grant: the existing tool permission,
execution-policy, formal verdict and budget checks still run before execution.
An explicit host opt-out is different from a missing sandbox. Native file tools
and external workers refuse the operation when their enabled sandbox cannot
be constructed. They have no excluded-command escape hatch.

The network policy currently has no domain-filtering proxy. Linux isolates
the network namespace if either domain list is populated; with neither list
it shares the host network while retaining seccomp hardening. Seatbelt's
current profile does not implement domain filtering. These are not equivalent
network policies; a domain list is not a working allowlist on both platforms.

## A machine without a sandbox

When the settings turn the sandbox on and the machine has none, Bash commands
run without it, unless `failIfUnavailable` is on. The file tools and the Git
commands of worktrees are refused either way. `-p` prints one line on standard
error at every run: that commands are not sandboxed, or that they will be
refused; whether bubblewrap is missing or is installed and cannot create a
sandbox, with the kernel setting that forbids it; and how to change that. The
refusal of a command says the same, and so does the text a failed check gives
the model. The result line
of `--json` and `--stream-json` has `"sandbox":"on"` or
`"sandbox":"unavailable"`, and no such field when the settings leave the
sandbox off. An AgentCore Session with a sandboxed shell does not start on such
a machine, and its diagnostic names the cause.

## Native filesystem operations

`packages/coding/src/sandbox/filesystem.zig` routes enabled native file access through
`metacodes-fs-helper`. The helper is built from
`packages/guard/src/sandbox_helper_root.zig` and installed in `bin/` for both the CLI and the
AgentCore bundle on Linux and macOS. Build it with `zig build sandbox:helper`.
Windows has no sandbox backend, so neither Windows package carries the helper.

The helper opens the target and, for Write, creates missing parent directories
inside the OS sandbox. For ApplyPatch it also removes a file, the target of
`Delete File` and the source of `Move to`, and renames one when `Move to` only
changes the spelling of its name. A bounded private Unix-socket protocol
carries one request: an open (path, access flags, mode and parent creation), a
removal (path only) or a rename (both paths, and whether an existing target is
replaced). SCM_RIGHTS returns the descriptor of an open. The controller uses that descriptor for existing ReadState,
exact-edit checks and file-change receipts rather than reopening its pathname.
The protocol is private implementation detail, not an AgentCore ABI extension.
The macOS executor uses `posix_spawn` with `POSIX_SPAWN_CLOEXEC_DEFAULT` and
explicit stdio actions; Linux closes inherited descriptors before `exec`.
Neither helper receives unrelated host file or directory descriptors.

The trusted Host may set `METACODES_SANDBOX_HELPER` to an absolute executable
path. Otherwise the executor takes the first helper that exists beside the
physical AgentCore shared library it was loaded from, beside its own physical
executable, or in the `bin/` next to the library's directory (the bundle
layout). The copy beside the library comes first because it was built with that
library.
There is no PATH search or project setting for this executable. An embedded
Host that links the static library must deploy the helper beside itself or
supply that absolute override; the bundle manifest inventories the helper and
its digest.

Read (including images), Write, Edit, NotebookEdit and ApplyPatch use the
filesystem helper when sandboxing is enabled. ApplyPatch reads every source
through it, and opens every other file it names to tell whether two names lead
to one file, before it changes anything, and a patch the sandbox stops part-way
reports each file as applied, partial, failed or rejected, as a failed write
does without a sandbox; the error names the files. A file a Skill includes
with `@path` is opened by the helper too, and is left as written when the
sandbox does not let it be read.

Language servers run outside the sandbox. The Read outline, CodeMap and
FindSymbol are refused while the sandbox is on, Grep leaves out the
definitions it otherwise adds, and edits carry no diagnostics. The tools stay
in the tool list, whose bytes do not depend on the sandbox.
Filesystem helper requests cannot turn off sandboxing or select a different
policy. The policy is assembled by the controller before launching the helper.

## Where each tool runs

`packages/coding/src/tools/sandbox_routes.zig` says for every registered tool
where its file and process work runs while the sandbox is on: `confined`,
`partly` (one form is confined and the entry says what the other does),
`refused`, `nested` (it only starts further tool calls), `session_state` or
`host_service`. The last three carry the reason. A registered tool without an
entry does not compile. `tests/component/sandbox_routes_test.zig` calls every
confined and refused tool in a real sandbox and again without one.
`scripts/tests/test_sandbox_routes_discipline.py` lists every process the host
packages start and every file the tools open without the helper.

Hooks, MCP servers and plugins are programs the user configured. They run
outside the sandbox, as they do in Claude Code.

## Git the host runs

`packages/base/src/util/controller_git.zig` builds every Git command line of
the host. In a sandboxed session these commands start no program the
repository names:

| Git would start | What the command line does |
| :- | :- |
| `.git/hooks` | `core.hooksPath=/dev/null` |
| `hook.<name>.command` (Git 2.54) | `hook.<name>.enabled=false` for each name the configuration holds |
| `core.fsmonitor` | `core.fsmonitor=false` |
| `filter.<name>.clean`, `smudge`, `process` | empty commands for each name |
| a transport, to fetch an object the repository lacks | `protocol.*.allow=never` |
| Git inside a submodule, for `status` and `diff` | `--ignore-submodules=dirty`, `--submodule=short` |
| `diff.external`, `diff.<name>.textconv` | `--no-ext-diff --no-textconv` |

In a sandboxed session Git itself is looked for in this order:

- macOS: the selected Xcode, the default Xcode, the Command Line Tools, the
  session's `PATH` without `/usr/bin` and `/bin`, then those two. The `git` in
  `/usr/bin` only starts the one of the developer tools, and it exists without
  them too;
- Linux: `/usr/bin`, `/bin`, then the session's `PATH`.

A `git` in a directory sandboxed commands may write is not used: the workspace,
the additional directories, `allowWrite` and the temporary directories of every
session this process had, until the process ends. Every directory and link on
the way to the file counts, also by its physical path, before each use. A file
that the user cannot replace, because neither it nor any directory on the way
is theirs or writable, may be used all the same; this does not hold for root.
When no `git` is left, the command is refused and the result names the file.
Other sessions of the process are not affected. Without a sandbox the system directories come
first, except for the status and diff of a check, and a `git` inside a
workspace is never used.

EnterWorktree, ExitWorktree and the worktree of a child agent or a process
teammate run inside the sandbox. They may write the workspace, the
repository's common Git directory and the new worktree. A new worktree is
registered empty and filled by a second command, whose overrides come from the
configuration the worktree itself sees. The host removes the worktree of a
child agent or teammate with Git outside the sandbox, which starts no
repository program, and only while the path is still the directory it made.

Git that walks a workspace runs inside the sandbox as well: the isolated
verifier's snapshot, Teamwork's tree ids, the test-integrity sensor, the
status and diff of a check and the status a child agent starts with.

| Command | May write |
| :- | :- |
| `status`, `diff` | nothing |
| `add` for a snapshot or a tree id | a new directory that holds only its index, and the repository's `objects` |
| `read-tree -u` that fills the snapshot | the snapshot |

`denyWrite` and `allowWrite` do not apply to these; the host names what they
may write. When `add` has ended the host copies the index out, deletes the
directory and works on its copy. The commit of a nested repository is read and
staged on its own.

The host takes the trees it is about to use into a repository of its own:
`pack-objects` reads them, and `index-pack` computes the name of every object
again from its content. An object whose content does not match its name is
missing there, and the snapshot or the merge fails. The snapshot
is checked out from its own copy, and Teamwork makes the patch from one, keeps
it in memory and passes it to `git apply` on standard input. The file
`merge.patch` is a record.

`denyRead` paths are settled when the session starts, to the physical places
they name then. Git leaves them out of a walk: an untracked file is not in the
snapshot, and a tracked one keeps the content the index has. It is never taken
for deleted, and what was left out is reported:

- when a path now leads somewhere else, nothing is verified: the verifier is
  unavailable, the test-integrity coverage is `git_failed`, a Teamwork run
  stops and a passing check counts as tainted;
- the verifier's packet lists each path left out;
- test integrity lists each one that holds tests under `unchecked`, and its
  outcome is `unchecked` instead of `clean`. A test whose recorded version in
  Git does not match its object name is listed there too, and so is the whole
  workspace when a tree or the commit does not;
- the host compares size, times and existence, never content, with those at
  the start of the run. A check that passes after such a path changed counts
  as tainted, and the user is told which path it was, and a verdict does not stand when one changes while the verifier
  works;
- the worktree of a child agent that holds such a path is kept.

The verifier is unavailable, and a Teamwork run does not start, when
`denyRead` covers the whole repository.

Two repository layouts are not supported while the sandbox is on: a submodule
as the workspace, and a Git directory elsewhere (`--separate-git-dir`). Git
cannot write there, and the result of EnterWorktree or of the child agent says
so. A Teamwork seat always has a sandbox, so a Teamwork run in such a workspace
does not start, also when the session has none, and its error is
`UnsupportedRepositoryLayout`. A partial clone that lacks objects cannot create a worktree or a snapshot,
since nothing here uses a transport. A process teammate whose worktree cannot
be made works in the shared directory, and the result says that and why.

Content filters do not run, so a file stored through one, as Git LFS does,
holds its stored form in the new worktree. EnterWorktree says so when Git
attributes name a filter; `git lfs pull` in the worktree fetches the contents.
The host's Git commands have an empty environment on Linux and macOS and do
not read `~/.gitconfig`, with or without a sandbox.

Without a sandbox these Git commands run the repository's own hooks and
filters.

## External harness workers

`packages/guard/src/sandbox/worker.zig` prepares a whole-process launch for arbitrary argv.
The Claude Code seat driver uses it for `--version`, `--help` and the actual
worker invocation. Each argument is quoted independently, and the enabled
sandbox must produce a confined launch. A missing or unusable backend stops
the seat before a compatibility probe runs.

The worker inherits the Host's read/write denials and network lists, not its
extra writable grants. Claude Code receives writable access to its workspace,
seat directory, temporary roots and its configured default state locations.
The factory forwards the same Host sandbox to either harness. Only the
trusted runtime's explicit `Options.sandbox=false` opts out; backend discovery
never selects that path implicitly.

## Validation

Tests execute real confined commands with no paid provider calls. They cover
allowed workspace reads/writes, denied and symlinked targets, native tool
results and mutation receipts, forbidden syscalls and inheritance, and the
external harness's probes and child processes. A fake harness records which
stages ran, so failure before launch cannot masquerade as successful isolation.
Linux behavior is exercised on the Linux devbox; macOS execution requires a
macOS runner, and Windows has no equivalent OS sandbox backend here.
