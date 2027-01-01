"""The installer scripts refuse to move an install to an older version even
when the release unit predates that check in `metacodes install` (releases up
to 0.5.0), and leave the decision to a unit that carries it.

Both scripts copy the installer's semantic-version order (apps/cli/src/app/install.zig
`isOlder` over std.SemanticVersion): install.sh `version_older` (sh + awk) and
install.ps1 `Test-OlderVersion`. They are held to the rows of
apps/cli/src/app/install.zig `version_order_cases`, the table `isOlder` itself is tested
against, so the three cannot drift apart unnoticed.

install.sh runs end to end against a stand-in release unit whose executable
records its arguments; install.ps1 is checked through its order function only
(its stand-in would have to be a Windows executable).

The same stand-in shows what install.sh tells a unit about where it came from,
for `metacodes update` (doc/UPDATE_DESIGN.md §3): a --dev unit is installed with
`--checkout <dir>`; a unit given `--release-base <base>` (a published release
fetched from a loopback mirror, or an archive named with the base, as the
CloudBase installer names it) is installed with that base when the unit's
`install --help` names that option; and a unit given neither is installed
without one, since `metacodes update` reads CloudBase whatever the install
records.
"""
import hashlib
import http.server
import io
import os
import re
import shutil
import socketserver
import subprocess
import sys
import tarfile
import tempfile
import threading
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
INSTALL_SH = ROOT / "scripts" / "install.sh"
INSTALL_PS1 = ROOT / "scripts" / "install.ps1"
INSTALL_ZIG = ROOT / "apps" / "cli" / "src" / "app" / "install.zig"


def order_cases():
    """(candidate, installed, candidate precedes installed) rows of
    `version_order_cases` in apps/cli/src/app/install.zig."""
    text = INSTALL_ZIG.read_text(encoding="utf-8")
    block = text.split("// BEGIN version order cases", 1)[1].split("// END version order cases", 1)[0]
    rows = [(a, b, c == "true") for a, b, c in re.findall(r'\.\{ "([^"]*)", "([^"]*)", (true|false) \}', block)]
    if len(rows) < 30:
        raise AssertionError(f"read only {len(rows)} version order rows from {INSTALL_ZIG}")
    return rows


def posix_shells():
    """/bin/sh plus every other POSIX shell found, once per real binary (on
    Linux /bin/sh is dash; on macOS it is bash in POSIX mode)."""
    found, seen = [], set()
    for name in ("/bin/sh", shutil.which("dash"), shutil.which("bash")):
        if name and os.path.exists(name):
            real = os.path.realpath(name)
            if real not in seen:
                seen.add(real)
                found.append(name)
    return found


# The executable of a release unit as far as install.sh can tell: it answers
# `install --help` (naming --allow-downgrade only when the unit carries the
# check) and records the arguments of the install it is asked to do.
STUB = """#!/bin/sh
if [ "$1" = install ] && [ "$2" = --help ]; then
  echo "usage: metacodes install --prefix <dir> [--upgrade]{guard_option} [--force]{source_options}{shared_option}{verbose_option}{sdk_option}{alias_option}" >&2
  exit 0
fi
printf '%s\\n' "$@" > "$STUB_ARGV"
"""


@unittest.skipUnless(os.name == "posix", "install.sh is the POSIX installer")
class InstallShTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = Path(self._tmp.name)
        (self.tmp / "home").mkdir()

    def tearDown(self):
        self._tmp.cleanup()

    def unit(self, version, guards, sources=False, parent=None, shared_state=False, verbose=False, drops_sdk=False, no_alias=False):
        """A release unit of `version`; `guards`: its install refuses
        downgrades; `sources`: it can record where it came from."""
        unit = Path(tempfile.mkdtemp(dir=parent or self.tmp, prefix="unit-"))
        (unit / "bin").mkdir()
        (unit / "manifest.json").write_text(
            '{\n  "schema_version": 2,\n  "vendor": "metask",\n  "name": "metacodes-cli",\n'
            f'  "release": {{\n    "version": "{version}",\n    "channel": "pre"\n  }}\n}}\n',
            encoding="utf-8",
        )
        exe = unit / "bin" / "metacodes"
        exe.write_text(
            STUB.replace("{guard_option}", " [--allow-downgrade]" if guards else "").replace(
                "{source_options}", " [--release-base <url> | --checkout <dir>]" if sources else ""
            ).replace("{shared_option}", " [--shared-state]" if shared_state else "").replace(
                "{verbose_option}", " [--verbose]" if verbose else ""
            ).replace("{sdk_option}", " [--sdk <agentcore-bundle-dir> | --no-sdk]" if drops_sdk else "").replace(
                "{alias_option}", " [--no-alias]" if no_alias else ""
            ),
            encoding="utf-8",
        )
        exe.chmod(0o755)
        return unit

    def prefix(self, installed):
        """An install prefix whose record names `installed` (none when None),
        written the way `metacodes install` writes it."""
        prefix = self.tmp / "opt" / "metacodes"
        record = prefix / "etc" / "metacodes"
        record.mkdir(parents=True, exist_ok=True)
        if installed is not None:
            (record / "install.json").write_text(
                f'{{\n  "schema_version": "metacodes-install-v1",\n  "version": "{installed}",\n  "state_root": "state"\n}}\n',
                encoding="utf-8",
            )
        return prefix

    def host(self, system, machine, translated=None, directory=None):
        """A PATH entry that makes install.sh see another host: `uname -s` /
        `uname -m` answer `system` / `machine`, and `sysctl -n
        sysctl.proc_translated` answers `translated` (1 in a Rosetta shell on
        Apple Silicon) or fails as on Linux and older macOS."""
        directory = directory or Path(tempfile.mkdtemp(dir=self.tmp, prefix="host-"))
        real_uname = shutil.which("uname")
        (directory / "uname").write_text(
            f'#!/bin/sh\ncase "$1" in -s) echo {system} ;; -m) echo {machine} ;; *) exec {real_uname} "$@" ;; esac\n',
            encoding="utf-8",
        )
        answer = f"echo {translated}; exit 0" if translated is not None else "exit 1"
        (directory / "sysctl").write_text(
            f'#!/bin/sh\nif [ "$1 $2" = "-n sysctl.proc_translated" ]; then {answer}; fi\nexit 1\n',
            encoding="utf-8",
        )
        for name in ("uname", "sysctl"):
            (directory / name).chmod(0o755)
        return directory

    def install(self, unit, prefix, *options, shell="/bin/sh", host=None, env=None, sdk=False, terminal=False):
        """Runs install.sh; returns (exit code, stderr, the unit's install
        arguments or None when the unit was not asked to install). A `unit` of
        None installs a published release (`options` name the mirror); `host`
        is a directory from host() to put first on PATH."""
        argv_file = self.tmp / "argv"
        if argv_file.exists():
            argv_file.unlink()
        path = os.environ.get("PATH", os.defpath)
        if terminal:
            import pty

            leader, follower = pty.openpty()
            chunks = []

            def drain():
                while True:
                    try:
                        chunk = os.read(leader, 4096)
                    except OSError:
                        return
                    if not chunk:
                        return
                    chunks.append(chunk)

            reader = threading.Thread(target=drain, daemon=True)
            reader.start()
        completed = subprocess.run(
            [shell, str(INSTALL_SH), "--no-link", *([] if sdk else ["--no-sdk"]), "--prefix", str(prefix), *options, *([str(unit)] if unit else [])],
            # A user locale whose collation is not ASCII order: the order must
            # not depend on it.
            env={
                "PATH": f"{host}{os.pathsep}{path}" if host else path,
                "HOME": str(self.tmp / "home"),
                "STUB_ARGV": str(argv_file),
                "LC_ALL": "en_US.UTF-8",
                **(env or {}),
            },
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=follower if terminal else subprocess.PIPE,
            text=True,
            timeout=60,
            check=False,
        )
        argv = argv_file.read_text(encoding="utf-8").splitlines() if argv_file.exists() else None
        if not terminal:
            return completed.returncode, completed.stderr, argv
        os.close(follower)
        reader.join(10)
        os.close(leader)
        return completed.returncode, b"".join(chunks).decode("utf-8", errors="replace"), argv

    def test_accepts_manifest_schema_2_and_rejects_unknown_versions(self):
        for schema, ok in ((2, True), (1, False), (3, False), (4, False)):
            with self.subTest(schema=schema):
                unit = self.unit("0.19.0", guards=True, sources=True, shared_state=True, drops_sdk=True)
                manifest = unit / "manifest.json"
                manifest.write_text(manifest.read_text(encoding="utf-8").replace('"schema_version": 2', f'"schema_version": {schema}'), encoding="utf-8")
                prefix = self.prefix(None)
                code, err, _ = self.install(unit, prefix, "--no-link")
                if ok:
                    self.assertEqual(code, 0, err)
                else:
                    self.assertNotEqual(code, 0)
                    self.assertIn("predates", err)

    def test_uninstall_protects_previous_state_after_switch_to_shared_state(self):
        prefix = self.prefix("0.6.0")
        shared = self.tmp / "home" / ".metacodes"
        shared.mkdir()
        shared_session = shared / "shared-session"
        shared_session.touch()
        record = prefix / "etc" / "metacodes" / "install.json"
        record.write_text(record.read_text(encoding="utf-8").replace('"state_root": "state"', f'"state_root": "{shared}"'), encoding="utf-8")
        legacy = prefix / "state"
        legacy.mkdir()
        old_session = legacy / ".old-session"
        old_session.write_text("history", encoding="utf-8")

        code, err, _ = self.install(None, prefix, "--uninstall")
        self.assertNotEqual(code, 0, err)
        self.assertIn(f"previous state remains in {legacy.resolve()}", err)
        self.assertEqual(old_session.read_text(encoding="utf-8"), "history")

        old_session.rename(self.tmp / "saved-session")
        unprintable = legacy / "\n"
        unprintable.touch()
        code, err, _ = self.install(None, prefix, "--uninstall")
        self.assertNotEqual(code, 0, err)
        self.assertTrue(unprintable.is_file())

        unprintable.rename(self.tmp / "saved-other-file")
        code, err, _ = self.install(None, prefix, "--uninstall")
        self.assertEqual(code, 0, err)
        self.assertFalse(prefix.exists())
        self.assertTrue(shared_session.is_file())

    def spawn_detached(self, script, *args):
        pid_file = Path(tempfile.mkdtemp(dir=self.tmp, prefix="pid-")) / "pid"
        launcher = '"$@" </dev/null >/dev/null 2>&1 & echo $! > "$PID_FILE"'
        subprocess.run(
            ["bash", "-c", launcher, "bash", "bash", "-c", script, *args],
            env={**os.environ, "PID_FILE": str(pid_file)},
            check=True,
            timeout=30,
        )
        pid = int(pid_file.read_text(encoding="utf-8").strip())
        self.addCleanup(self.kill_quietly, pid)
        return pid

    @staticmethod
    def kill_quietly(pid):
        try:
            os.kill(pid, 9)
        except ProcessLookupError:
            pass

    @staticmethod
    def alive(pid):
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return False
        return True

    def wait_for_child(self, parent):
        for _ in range(100):
            listed = subprocess.run(["ps", "-A", "-o", "pid=", "-o", "ppid="], capture_output=True, text=True, check=True).stdout
            for line in listed.splitlines():
                pid, ppid = line.split()
                if int(ppid) == parent:
                    return int(pid)
            threading.Event().wait(0.1)
        self.fail(f"process {parent} started no child")

    def tinykg_service(self, prefix):
        phys = prefix.resolve()
        script = (
            'exec -a "$1/bin/metacodes-runner --state-dir $1/state kgd" bash -c '
            '\'(exec -a "$0/vendor/tinykg/tinykgd --store $0/state/kg/store.kg.v2" sleep 300) & '
            'child=$!; trap "kill $child; exit 0" TERM; wait\' "$1"'
        )
        host = self.spawn_detached(script, "service", str(phys))
        daemon = self.wait_for_child(host)
        self.addCleanup(self.kill_quietly, daemon)
        return host, daemon

    def test_uninstall_stops_the_installs_tinykg_service_and_removes_the_install(self):
        prefix = self.prefix("0.6.0")
        host, daemon = self.tinykg_service(prefix)

        code, err, _ = self.install(None, prefix, "--uninstall")
        self.assertEqual(code, 0, err)
        self.assertIn("stopped this install's TinyKG service", err)
        self.assertFalse(self.alive(host))
        self.assertFalse(self.alive(daemon))
        self.assertFalse(prefix.exists())

    def test_uninstall_refuses_while_a_session_runs_and_leaves_the_service_alone(self):
        prefix = self.prefix("0.6.0")
        host, daemon = self.tinykg_service(prefix)
        session = self.spawn_detached('exec -a "$1/bin/metacodes" sleep 300', "session", str(prefix.resolve()))

        code, err, _ = self.install(None, prefix, "--uninstall")
        self.assertNotEqual(code, 0, err)
        self.assertIn(f"pids: {session}", err)
        self.assertTrue(self.alive(host))
        self.assertTrue(self.alive(daemon))
        self.assertTrue(prefix.exists())

    def test_uninstall_refuses_session_whose_arguments_mention_kgd_without_killing_it(self):
        prefix = self.prefix("0.6.0")
        host, daemon = self.tinykg_service(prefix)
        session = self.spawn_detached('exec -a "$1/bin/metacodes -p explain kgd" sleep 300', "session", str(prefix.resolve()))

        code, err, _ = self.install(None, prefix, "--uninstall")
        self.assertNotEqual(code, 0, err)
        self.assertIn(f"pids: {session}", err)
        self.assertTrue(self.alive(session))
        self.assertTrue(self.alive(host))
        self.assertTrue(self.alive(daemon))
        self.assertTrue(prefix.exists())

    def test_uninstall_refuses_session_under_prefix_path_containing_kgd_without_killing_it(self):
        prefix = self.tmp / "my kgd dir" / "opt" / "metacodes"
        record = prefix / "etc" / "metacodes"
        record.mkdir(parents=True)
        (record / "install.json").write_text(
            '{\n  "schema_version": "metacodes-install-v1",\n  "version": "0.6.0",\n  "state_root": "state"\n}\n',
            encoding="utf-8",
        )
        session = self.spawn_detached('exec -a "$1/bin/metacodes" sleep 300', "session", str(prefix.resolve()))

        code, err, _ = self.install(None, prefix, "--uninstall")
        self.assertNotEqual(code, 0, err)
        self.assertIn(f"pids: {session}", err)
        self.assertTrue(self.alive(session))
        self.assertTrue(prefix.exists())

    def test_uninstall_stops_single_engine_metacodes_kgd_service(self):
        prefix = self.prefix("0.19.0")
        phys = prefix.resolve()
        script = (
            'exec -a "$1/bin/metacodes --state-dir $1/state kgd" bash -c '
            '\'(exec -a "$0/vendor/tinykg/tinykgd --store $0/state/kg/store.kg.v2" sleep 300) & '
            'child=$!; trap "kill $child; exit 0" TERM; wait\' "$1"'
        )
        host = self.spawn_detached(script, "service", str(phys))
        daemon = self.wait_for_child(host)
        self.addCleanup(self.kill_quietly, daemon)

        code, err, _ = self.install(None, prefix, "--uninstall")
        self.assertEqual(code, 0, err)
        self.assertIn("stopped this install's TinyKG service", err)
        self.assertFalse(self.alive(host))
        self.assertFalse(self.alive(daemon))
        self.assertFalse(prefix.exists())

    def test_uninstall_leaves_a_sibling_install_whose_name_extends_this_ones_alone(self):
        prefix = self.prefix("0.6.0")
        sibling = (self.tmp / "opt" / "metacodes-dev").resolve()
        (sibling / "bin").mkdir(parents=True)
        host, daemon = self.tinykg_service(sibling)
        session = self.spawn_detached('exec -a "$1/bin/metacodes" sleep 300', "session", str(sibling))

        code, err, _ = self.install(None, prefix, "--uninstall")
        self.assertEqual(code, 0, err)
        self.assertNotIn("pids:", err)
        self.assertNotIn("stopped this install's TinyKG service", err)
        self.assertFalse(prefix.exists())
        self.assertTrue(self.alive(host))
        self.assertTrue(self.alive(daemon))
        self.assertTrue(self.alive(session))
        self.assertTrue(sibling.is_dir())

    def write_install_record(self, prefix, version="0.19.0", state_root="state"):
        record = prefix / "etc" / "metacodes"
        record.mkdir(parents=True, exist_ok=True)
        (record / "install.json").write_text(
            f'{{\n  "schema_version": "metacodes-install-v1",\n  "version": "{version}",\n  "state_root": "{state_root}"\n}}\n',
            encoding="utf-8",
        )
        return prefix

    def test_uninstall_delegates_to_installed_metacodes_uninstall_and_preserves_output_and_exit_code(self):
        with self.subTest("delegates stdout, stderr, exit 0, and METACODES_LAUNCHER"):
            prefix = self.write_install_record(self.tmp / "opt" / "delegate-ok")
            trace = self.tmp / "delegate-ok.trace"
            exe = prefix / "bin" / "metacodes"
            exe.parent.mkdir(parents=True)
            exe.write_text(
                "#!/bin/sh\n"
                'if [ "${1:-}" = uninstall ] && [ "${2:-}" = --help ]; then\n'
                '  echo "usage: metacodes uninstall"\n'
                '  echo "A state root inside the prefix keeps its project-rules folder."\n'
                "  exit 0\n"
                "fi\n"
                'printf \'%s\\n\' "argv:$*" "launcher:${METACODES_LAUNCHER:-}" > "$TRACE_FILE"\n'
                'echo "uninstall-stdout"\n'
                'echo "uninstall-stderr" >&2\n'
                "exit 0\n",
                encoding="utf-8",
            )
            exe.chmod(0o755)
            link_dir = self.tmp / "links"
            link_dir.mkdir()
            launcher = link_dir / "metacodes"
            launcher.write_text("#!/bin/sh\n", encoding="utf-8")

            completed = subprocess.run(
                ["/bin/sh", str(INSTALL_SH), "--prefix", str(prefix), "--link", str(link_dir), "--uninstall"],
                env={
                    "PATH": os.environ.get("PATH", os.defpath),
                    "HOME": str(self.tmp / "home"),
                    "TRACE_FILE": str(trace),
                    "LC_ALL": "en_US.UTF-8",
                },
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                timeout=60,
                check=False,
            )
            self.assertEqual(completed.returncode, 0, completed.stderr)
            self.assertEqual(completed.stdout, "uninstall-stdout\n")
            self.assertEqual(completed.stderr, "uninstall-stderr\n")
            self.assertEqual(trace.read_text(encoding="utf-8").splitlines(), ["argv:uninstall", f"launcher:{launcher}"])
            self.assertTrue(prefix.is_dir())

        with self.subTest("preserves non-zero exit code and clears METACODES_LAUNCHER with --no-link"):
            prefix = self.write_install_record(self.tmp / "opt" / "delegate-fail")
            trace = self.tmp / "delegate-fail.trace"
            exe = prefix / "bin" / "metacodes"
            exe.parent.mkdir(parents=True)
            exe.write_text(
                "#!/bin/sh\n"
                'if [ "${1:-}" = uninstall ] && [ "${2:-}" = --help ]; then\n'
                '  echo "usage: metacodes uninstall"\n'
                '  echo "A state root inside the prefix keeps its project-rules folder."\n'
                "  exit 0\n"
                "fi\n"
                'printf \'%s\\n\' "argv:$*" "launcher:${METACODES_LAUNCHER:-}" > "$TRACE_FILE"\n'
                'echo "err-out"\n'
                'echo "err-msg" >&2\n'
                "exit 2\n",
                encoding="utf-8",
            )
            exe.chmod(0o755)

            completed = subprocess.run(
                ["/bin/sh", str(INSTALL_SH), "--no-link", "--prefix", str(prefix), "--uninstall"],
                env={
                    "PATH": os.environ.get("PATH", os.defpath),
                    "HOME": str(self.tmp / "home"),
                    "METACODES_LAUNCHER": "/stale/launcher",
                    "TRACE_FILE": str(trace),
                    "LC_ALL": "en_US.UTF-8",
                },
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                timeout=60,
                check=False,
            )
            self.assertEqual(completed.returncode, 2, completed.stderr)
            self.assertEqual(completed.stdout, "err-out\n")
            self.assertEqual(completed.stderr, "err-msg\n")
            self.assertEqual(trace.read_text(encoding="utf-8").splitlines(), ["argv:uninstall", "launcher:"])
            self.assertTrue(prefix.is_dir())

        with self.subTest("does not delegate through a symlinked bin/metacodes"):
            prefix = self.write_install_record(self.tmp / "opt" / "delegate-symlink")
            outside = self.tmp / "outside-exe"
            trace = self.tmp / "delegate-symlink.trace"
            outside.write_text(
                "#!/bin/sh\n"
                'echo called > "$TRACE_FILE"\n'
                'echo "usage: metacodes uninstall"\n'
                'echo "A state root inside the prefix keeps its project-rules folder."\n'
                "exit 0\n",
                encoding="utf-8",
            )
            outside.chmod(0o755)
            (prefix / "bin").mkdir(parents=True)
            (prefix / "bin" / "metacodes").symlink_to(outside)

            code, err, _ = self.install(None, prefix, "--uninstall", env={"TRACE_FILE": str(trace)})
            self.assertEqual(code, 0, err)
            self.assertFalse(trace.exists())
            self.assertFalse(prefix.exists())

        with self.subTest("does not delegate to 0.18.x binary lacking project-rules protection"):
            prefix = self.write_install_record(self.tmp / "opt" / "delegate-legacy-018", version="0.18.2")
            trace = self.tmp / "delegate-legacy-018.trace"
            exe = prefix / "bin" / "metacodes"
            exe.parent.mkdir(parents=True)
            exe.write_text(
                "#!/bin/sh\n"
                'if [ "${1:-}" = uninstall ] && [ "${2:-}" = --help ]; then\n'
                '  echo "usage: metacodes uninstall"\n'
                "  exit 0\n"
                "fi\n"
                'echo delegated > "$TRACE_FILE"\n'
                "exit 0\n",
                encoding="utf-8",
            )
            exe.chmod(0o755)
            rule = prefix / "state" / "custom" / "project-rules" / "rule.md"
            rule.parent.mkdir(parents=True)
            rule.write_text("rule", encoding="utf-8")

            code, err, _ = self.install(None, prefix, "--uninstall", env={"TRACE_FILE": str(trace)})
            self.assertNotEqual(code, 0, err)
            self.assertFalse(trace.exists())
            self.assertIn(f"({rule.parent.resolve()})", err)
            self.assertIn("manually", err)
            self.assertEqual(rule.read_text(encoding="utf-8"), "rule")

        with self.subTest("does not delegate to 0.18.x binary when METASK_HOME overlaps prefix"):
            prefix = self.write_install_record(self.tmp / "opt" / "delegate-legacy-metask", version="0.18.2")
            trace = self.tmp / "delegate-legacy-metask.trace"
            exe = prefix / "bin" / "metacodes"
            exe.parent.mkdir(parents=True)
            exe.write_text(
                "#!/bin/sh\n"
                'if [ "${1:-}" = uninstall ] && [ "${2:-}" = --help ]; then\n'
                '  echo "usage: metacodes uninstall"\n'
                "  exit 0\n"
                "fi\n"
                'echo delegated > "$TRACE_FILE"\n'
                "exit 0\n",
                encoding="utf-8",
            )
            exe.chmod(0o755)
            shared = prefix / "state" / ".metask"
            marker = shared / "marker.txt"
            marker.parent.mkdir(parents=True)
            marker.write_text("keep", encoding="utf-8")

            code, err, _ = self.install(
                None,
                prefix,
                "--uninstall",
                env={"TRACE_FILE": str(trace), "METASK_HOME": str(shared)},
            )
            self.assertNotEqual(code, 0, err)
            self.assertFalse(trace.exists())
            self.assertIn("overlaps the shared metask directory", err)
            self.assertEqual(marker.read_text(encoding="utf-8"), "keep")

    def test_uninstall_fallback_refuses_project_rules_and_session_data_and_gives_manual_guidance(self):
        with self.subTest("old binary without uninstall refuses when project-rules exist"):
            prefix = self.write_install_record(self.tmp / "opt" / "fallback-rules", version="0.10.0")
            exe = prefix / "bin" / "metacodes"
            exe.parent.mkdir(parents=True)
            exe.write_text('#!/bin/sh\necho "usage: metacodes [options]"\nexit 0\n', encoding="utf-8")
            exe.chmod(0o755)
            rule = prefix / "state" / "projects" / "0123456789abcdef" / "project-rules" / "rule.md"
            rule.parent.mkdir(parents=True)
            rule.write_text("rule", encoding="utf-8")

            code, err, _ = self.install(None, prefix, "--uninstall")
            self.assertNotEqual(code, 0, err)
            self.assertIn(f"({(prefix / 'state' / 'projects').resolve()})", err)
            self.assertIn("manually", err)
            self.assertEqual(rule.read_text(encoding="utf-8"), "rule")

        with self.subTest("standalone project-rules without projects or sessions ancestor is matched directly"):
            prefix = self.write_install_record(self.tmp / "opt" / "fallback-standalone-rules", version="0.10.0")
            rule = prefix / "state" / "custom" / "project-rules" / "rule.md"
            rule.parent.mkdir(parents=True)
            rule.write_text("rule", encoding="utf-8")

            code, err, _ = self.install(None, prefix, "--uninstall")
            self.assertNotEqual(code, 0, err)
            self.assertIn(f"({rule.parent.resolve()})", err)
            self.assertIn("manually", err)
            self.assertEqual(rule.read_text(encoding="utf-8"), "rule")

        with self.subTest("broken binary refuses when project session transcripts exist"):
            prefix = self.write_install_record(self.tmp / "opt" / "fallback-transcript")
            exe = prefix / "bin" / "metacodes"
            exe.parent.mkdir(parents=True)
            exe.write_text("#!/bin/sh\nexit 1\n", encoding="utf-8")
            exe.chmod(0o755)
            transcript = prefix / "state" / "projects" / "0123456789abcdef" / "sess-1" / "transcript.jsonl"
            transcript.parent.mkdir(parents=True)
            transcript.write_text("{}\n", encoding="utf-8")

            code, err, _ = self.install(None, prefix, "--uninstall")
            self.assertNotEqual(code, 0, err)
            self.assertIn(f"({(prefix / 'state' / 'projects').resolve()})", err)
            self.assertIn("manually", err)
            self.assertEqual(transcript.read_text(encoding="utf-8"), "{}\n")

        for transcript_name in ("transcript.jsonl", "transcript.jsonl.1"):
            with self.subTest(f"standalone {transcript_name} without projects or sessions ancestor is matched directly"):
                prefix = self.write_install_record(self.tmp / "opt" / f"fallback-standalone-{transcript_name}")
                transcript = prefix / "state" / "custom" / transcript_name
                transcript.parent.mkdir(parents=True)
                transcript.write_text("{}\n", encoding="utf-8")

                code, err, _ = self.install(None, prefix, "--uninstall")
                self.assertNotEqual(code, 0, err)
                self.assertIn(f"({transcript.resolve()})", err)
                self.assertIn("manually", err)
                self.assertEqual(transcript.read_text(encoding="utf-8"), "{}\n")

        with self.subTest("missing binary refuses when sessions directory has data"):
            prefix = self.write_install_record(self.tmp / "opt" / "fallback-sessions")
            marker = prefix / "state" / "sessions" / "keep.txt"
            marker.parent.mkdir(parents=True)
            marker.write_text("keep", encoding="utf-8")

            code, err, _ = self.install(None, prefix, "--uninstall")
            self.assertNotEqual(code, 0, err)
            self.assertIn(f"({(prefix / 'state' / 'sessions').resolve()})", err)
            self.assertIn("manually", err)
            self.assertEqual(marker.read_text(encoding="utf-8"), "keep")

        with self.subTest("unreadable directory fails closed"):
            if os.geteuid() != 0:
                prefix = self.write_install_record(self.tmp / "opt" / "fallback-unreadable")
                sealed = prefix / "state" / "projects" / "0123456789abcdef"
                rule = sealed / "project-rules" / "rule.md"
                rule.parent.mkdir(parents=True)
                rule.write_text("rule", encoding="utf-8")
                sealed.chmod(0o000)
                self.addCleanup(lambda: sealed.exists() and sealed.chmod(0o755))

                code, err, _ = self.install(None, prefix, "--uninstall")
                if sealed.exists():
                    sealed.chmod(0o755)
                self.assertNotEqual(code, 0, err)
                self.assertIn(f"cannot inspect {prefix.resolve()} for project rules or session data", err)
                self.assertTrue((prefix / "etc" / "metacodes" / "install.json").is_file())
                self.assertEqual(rule.read_text(encoding="utf-8"), "rule")

        with self.subTest("clean old binary install without rules or sessions removes cleanly"):
            prefix = self.write_install_record(self.tmp / "opt" / "fallback-clean", version="0.10.0")
            exe = prefix / "bin" / "metacodes"
            exe.parent.mkdir(parents=True)
            exe.write_text('#!/bin/sh\necho "usage: metacodes [options]"\nexit 0\n', encoding="utf-8")
            exe.chmod(0o755)
            (prefix / "state" / "projects").mkdir(parents=True)
            (prefix / "state" / "config.json").write_text("{}", encoding="utf-8")

            code, err, _ = self.install(None, prefix, "--uninstall")
            self.assertEqual(code, 0, err)
            self.assertFalse(prefix.exists())

    def test_uninstall_fallback_refuses_prefix_or_state_overlapping_shared_metask(self):
        with self.subTest("prefix contains METASK_HOME"):
            prefix = self.write_install_record(self.tmp / "opt" / "contains-metask")
            shared = prefix / "state" / ".metask"
            marker = shared / "marker.txt"
            marker.parent.mkdir(parents=True)
            marker.write_text("keep", encoding="utf-8")
            code, err, _ = self.install(None, prefix, "--uninstall", env={"METASK_HOME": str(shared)})
            self.assertNotEqual(code, 0, err)
            self.assertIn("it overlaps the shared metask directory", err)
            self.assertEqual(marker.read_text(encoding="utf-8"), "keep")

        with self.subTest("prefix inside METASK_HOME"):
            shared = self.tmp / "shared-metask"
            marker = shared / "marker.txt"
            marker.parent.mkdir(parents=True)
            marker.write_text("keep", encoding="utf-8")
            prefix = self.write_install_record(shared / "install")
            code, err, _ = self.install(None, prefix, "--uninstall", env={"METASK_HOME": str(shared)})
            self.assertNotEqual(code, 0, err)
            self.assertIn("it overlaps the shared metask directory", err)
            self.assertEqual(marker.read_text(encoding="utf-8"), "keep")
            self.assertTrue(prefix.is_dir())

        with self.subTest("prefix inside default HOME/.metask"):
            default_metask = self.tmp / "home" / ".metask"
            marker = default_metask / "marker.txt"
            marker.parent.mkdir(parents=True)
            marker.write_text("keep", encoding="utf-8")
            prefix = self.write_install_record(default_metask / "install")
            code, err, _ = self.install(None, prefix, "--uninstall")
            self.assertNotEqual(code, 0, err)
            self.assertIn("it overlaps the shared metask directory", err)
            self.assertEqual(marker.read_text(encoding="utf-8"), "keep")
            self.assertTrue(prefix.is_dir())

        with self.subTest("invalid or dangling METASK_HOME fails closed"):
            prefix = self.write_install_record(self.tmp / "opt" / "bad-metask")
            dangling = self.tmp / "dangling-metask"
            dangling.symlink_to(self.tmp / "never-created")
            for bad, expected in (
                ("rel/metask", "METASK_HOME (rel/metask) is not a valid absolute path"),
                (str(dangling), "could not safely verify overlap with the shared metask directory"),
            ):
                code, err, _ = self.install(None, prefix, "--uninstall", env={"METASK_HOME": bad})
                self.assertNotEqual(code, 0, err)
                self.assertIn(expected, err)
                self.assertTrue((prefix / "etc" / "metacodes" / "install.json").is_file())

        with self.subTest("symlinked state pointing to METASK_HOME is refused"):
            shared = self.tmp / "external-metask"
            marker = shared / "marker.txt"
            marker.parent.mkdir(parents=True)
            marker.write_text("keep", encoding="utf-8")
            prefix = self.write_install_record(self.tmp / "opt" / "linked-state")
            (prefix / "state").symlink_to(shared, target_is_directory=True)
            code, err, _ = self.install(None, prefix, "--uninstall", env={"METASK_HOME": str(shared)})
            self.assertNotEqual(code, 0, err)
            self.assertIn(
                f"{prefix.resolve() / 'state'} overlaps the shared metask directory {shared.resolve()}",
                err,
            )
            self.assertTrue((prefix / "state").is_symlink())
            self.assertEqual(marker.read_text(encoding="utf-8"), "keep")

    def test_uninstall_fallback_refuses_ambiguous_state_root_and_resolves_symlinked_prefixes(self):
        with self.subTest("empty state_root is refused"):
            prefix = self.write_install_record(self.tmp / "opt" / "empty-state-root", state_root="")
            (prefix / "config.json").write_text("{}", encoding="utf-8")
            code, err, _ = self.install(None, prefix, "--uninstall")
            self.assertNotEqual(code, 0, err)
            self.assertIn("empty state_root", err)
            self.assertEqual((prefix / "config.json").read_text(encoding="utf-8"), "{}")

        for label, bad_state in (
            ("dot state_root", "."),
            ("parent state_root", ".."),
        ):
            with self.subTest(label):
                prefix = self.write_install_record(self.tmp / "opt" / f"bad-{label.replace(' ', '-')}", state_root=bad_state)
                (prefix / "config.json").write_text("{}", encoding="utf-8")
                code, err, _ = self.install(None, prefix, "--uninstall")
                self.assertNotEqual(code, 0, err)
                self.assertIn("equals or contains the install prefix", err)
                self.assertEqual((prefix / "config.json").read_text(encoding="utf-8"), "{}")

        with self.subTest("absolute state_root equal to prefix through symlinked parent is refused"):
            real_parent = self.tmp / "real-parent-eq"
            real_parent.mkdir()
            link_parent = self.tmp / "link-parent-eq"
            link_parent.symlink_to(real_parent, target_is_directory=True)
            prefix = self.write_install_record(real_parent / "mc", state_root=f"{link_parent}/mc//")
            (prefix / "config.json").write_text("{}", encoding="utf-8")
            code, err, _ = self.install(None, prefix, "--uninstall")
            self.assertNotEqual(code, 0, err)
            self.assertIn("equals or contains the install prefix", err)
            self.assertEqual((prefix / "config.json").read_text(encoding="utf-8"), "{}")

        with self.subTest("relative --prefix and extra slashes through symlinked parent still enforce shared metask overlap"):
            real_parent = self.tmp / "real-parent-rel"
            real_parent.mkdir()
            link_parent = self.tmp / "link-parent-rel"
            link_parent.symlink_to(real_parent, target_is_directory=True)
            shared = self.tmp / "shared-via-symlink"
            marker = shared / "marker.txt"
            marker.parent.mkdir(parents=True)
            marker.write_text("keep", encoding="utf-8")
            prefix = self.write_install_record(real_parent / "mc", state_root=f"{link_parent}/mc/state")
            (prefix / "state").symlink_to(shared, target_is_directory=True)

            rel_run = subprocess.run(
                ["/bin/sh", str(INSTALL_SH), "--no-link", "--no-sdk", "--prefix", "./mc", "--uninstall"],
                cwd=str(link_parent),
                env={
                    "PATH": os.environ.get("PATH", os.defpath),
                    "HOME": str(self.tmp / "home"),
                    "METASK_HOME": str(shared),
                    "LC_ALL": "en_US.UTF-8",
                },
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                timeout=60,
                check=False,
            )
            self.assertNotEqual(rel_run.returncode, 0, rel_run.stderr)
            self.assertIn("overlaps the shared metask directory", rel_run.stderr)
            self.assertEqual(marker.read_text(encoding="utf-8"), "keep")

            slash_run = subprocess.run(
                ["/bin/sh", str(INSTALL_SH), "--no-link", "--no-sdk", "--prefix", f"{link_parent}/mc//", "--uninstall"],
                env={
                    "PATH": os.environ.get("PATH", os.defpath),
                    "HOME": str(self.tmp / "home"),
                    "METASK_HOME": str(shared),
                    "LC_ALL": "en_US.UTF-8",
                },
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                timeout=60,
                check=False,
            )
            self.assertNotEqual(slash_run.returncode, 0, slash_run.stderr)
            self.assertIn("overlaps the shared metask directory", slash_run.stderr)
            self.assertEqual(marker.read_text(encoding="utf-8"), "keep")

        with self.subTest("relative --prefix with non-physical absolute inside state_root removes clean install"):
            real_parent = self.tmp / "real-parent-clean"
            real_parent.mkdir()
            link_parent = self.tmp / "link-parent-clean"
            link_parent.symlink_to(real_parent, target_is_directory=True)
            prefix = self.write_install_record(real_parent / "mc", state_root=f"{link_parent}/mc/state")
            (prefix / "state").mkdir()
            (prefix / "state" / "config.json").write_text("{}", encoding="utf-8")

            clean_run = subprocess.run(
                ["/bin/sh", str(INSTALL_SH), "--no-link", "--no-sdk", "--prefix", "./mc", "--uninstall"],
                cwd=str(link_parent),
                env={
                    "PATH": os.environ.get("PATH", os.defpath),
                    "HOME": str(self.tmp / "home"),
                    "LC_ALL": "en_US.UTF-8",
                },
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                timeout=60,
                check=False,
            )
            self.assertEqual(clean_run.returncode, 0, clean_run.stderr)
            self.assertFalse(prefix.exists())

        with self.subTest("relative HOME fails closed"):
            prefix = self.write_install_record(self.tmp / "opt" / "rel-home")
            code, err, _ = self.install(None, prefix, "--uninstall", env={"HOME": "rel/home"})
            self.assertNotEqual(code, 0, err)
            self.assertIn("HOME (rel/home) is not a valid absolute path", err)
            self.assertTrue((prefix / "etc" / "metacodes" / "install.json").is_file())

    def run_without_home(self, home, *options, shell="/bin/sh"):
        argv_file = self.tmp / "argv"
        if argv_file.exists():
            argv_file.unlink()
        env = {
            "PATH": os.environ.get("PATH", os.defpath),
            "STUB_ARGV": str(argv_file),
            "LC_ALL": "en_US.UTF-8",
        }
        if home is not None:
            env["HOME"] = home
        completed = subprocess.run(
            [shell, str(INSTALL_SH), "--no-sdk", *options],
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=60,
            check=False,
        )
        argv = argv_file.read_text(encoding="utf-8").splitlines() if argv_file.exists() else None
        return completed.returncode, completed.stderr, argv

    def test_without_a_home_the_default_prefix_or_launcher_directory_is_refused_before_the_unit_runs(self):
        unit = self.unit("0.6.0", True, shared_state=True)
        link = self.tmp / "links"
        prefix = self.tmp / "opt" / "metacodes"
        for shell in posix_shells():
            for home in (None, ""):
                for options in ((str(unit),), ("--no-link", str(unit)), ("--prefix", str(prefix), str(unit)), ("--link", str(link), str(unit))):
                    with self.subTest(shell=shell, home=home, options=options):
                        code, err, argv = self.run_without_home(home, *options, shell=shell)
                        self.assertNotEqual(code, 0, err)
                        self.assertIn("HOME is not set", err)
                        self.assertIn("--prefix", err)
                        self.assertIsNone(argv)
                        self.assertFalse((self.tmp / ".local").exists())

    def test_without_a_home_an_install_named_by_prefix_and_link_runs_without_shared_state(self):
        unit = self.unit("0.6.0", True, shared_state=True)
        prefix = self.tmp / "opt" / "metacodes"
        link = self.tmp / "links"
        for shell in posix_shells():
            for home in (None, ""):
                for link_options in (("--no-link",), ("--link", str(link))):
                    with self.subTest(shell=shell, home=home, link=link_options):
                        code, err, argv = self.run_without_home(home, "--prefix", str(prefix), *link_options, str(unit), shell=shell)
                        self.assertEqual(code, 0, err)
                        self.assertEqual(argv[argv.index("--prefix") + 1], str(prefix))
                        self.assertNotIn("--shared-state", argv)
                        if link_options[0] == "--link":
                            self.assertEqual(argv[argv.index("--link") + 1], str(link))
                        else:
                            self.assertNotIn("--link", argv)

    def test_without_a_home_an_uninstall_named_by_prefix_removes_the_install(self):
        for shell in posix_shells():
            for home in (None, ""):
                with self.subTest(shell=shell, home=home):
                    prefix = self.prefix("0.6.0")
                    code, err, _ = self.run_without_home(home, "--prefix", str(prefix), "--no-link", "--uninstall", shell=shell)
                    self.assertEqual(code, 0, err)
                    self.assertFalse(prefix.exists())

    def test_only_standard_releases_with_support_receive_shared_state(self):
        home = self.tmp / "home"
        prefix = home / ".local" / "opt" / "metacodes"
        unit = self.unit("0.6.0", True, shared_state=True)
        code, err, argv = self.install(unit, prefix)
        self.assertEqual(code, 0, err)
        self.assertIn("--shared-state", argv)
        self.assertNotIn("--state-dir", argv)

        explicit = str(home / "custom state")
        code, err, argv = self.install(unit, prefix, "--state-dir", explicit)
        self.assertEqual(code, 0, err)
        self.assertNotIn("--shared-state", argv)
        self.assertEqual(argv[argv.index("--state-dir") + 1], explicit)

        code, err, argv = self.install(unit, self.prefix(None))
        self.assertEqual(code, 0, err)
        self.assertNotIn("--shared-state", argv)

        code, err, argv = self.install(self.unit("0.5.0", True), prefix)
        self.assertEqual(code, 0, err)
        self.assertNotIn("--shared-state", argv)

    def broken_unit(self, body):
        unit = self.unit("0.19.0", True, shared_state=True)
        exe = unit / "bin" / "metacodes"
        exe.write_text("#!/bin/sh\necho call >> \"$STUB_CALLS\"\n" + body, encoding="utf-8")
        exe.chmod(0o755)
        return unit

    def test_a_unit_whose_help_crashes_or_prints_nothing_stops_the_install_and_changes_nothing(self):
        home = self.tmp / "home"
        prefix = home / ".local" / "opt" / "metacodes"
        calls = self.tmp / "calls"
        for name, body, detail in (
            ("crash", "kill -SEGV $$\n", "killed by signal 11"),
            ("empty", "exit 0\n", "exit 0 with no output"),
            ("failure", "echo oops >&2\nexit 3\n", "exit code 3"),
        ):
            with self.subTest(case=name):
                if calls.exists():
                    calls.unlink()
                code, err, argv = self.install(self.broken_unit(body), prefix, env={"STUB_CALLS": str(calls)})
                self.assertNotEqual(code, 0, err)
                self.assertIn("the program in this package cannot run on this machine", err)
                self.assertIn(detail, err)
                self.assertIn("nothing was changed", err)
                self.assertIsNone(argv)
                self.assertEqual(calls.read_text(encoding="utf-8").count("call"), 2)
                self.assertFalse(prefix.exists())
                self.assertFalse((home / ".metacodes").exists())
                self.assertFalse((home / ".metask").exists())

    def test_an_older_unit_whose_help_works_but_lacks_shared_state_still_installs_without_it(self):
        prefix = self.tmp / "home" / ".local" / "opt" / "metacodes"
        code, err, argv = self.install(self.unit("0.18.2", True, sources=True), prefix)
        self.assertEqual(code, 0, err)
        self.assertIsNotNone(argv)
        self.assertNotIn("--shared-state", argv)
        self.assertNotIn("cannot run on this machine", err)

    def test_an_earlier_unit_is_held_to_the_installers_version_order(self):
        cases = order_cases()
        for shell in posix_shells():
            for candidate, installed, older in cases:
                with self.subTest(shell=shell, candidate=candidate, installed=installed):
                    code, err, argv = self.install(self.unit(candidate, False), self.prefix(installed), shell=shell)
                    if older:
                        self.assertNotEqual(code, 0, err)
                        self.assertIn(f"holds metacodes {installed}, newer than {candidate}", err)
                        self.assertIsNone(argv, "the unit was asked to install over a newer version")
                    else:
                        self.assertEqual(code, 0, err)
                        self.assertNotIn("newer than", err)
                        self.assertIsNotNone(argv)

    def test_an_earlier_unit_downgrades_only_when_asked_and_never_sees_the_option(self):
        unit, prefix = self.unit("0.5.0", False), self.prefix("0.6.0")
        code, err, argv = self.install(unit, prefix, "--allow-downgrade")
        self.assertEqual(code, 0, err)
        self.assertIn("replacing metacodes 0.6.0 with the older 0.5.0", err)
        self.assertIn("--upgrade", argv)
        self.assertNotIn("--allow-downgrade", argv)  # it would reject it as unknown

        code, err, argv = self.install(unit, prefix, "--force")
        self.assertEqual(code, 0, err)
        self.assertIn("--force", argv)
        self.assertNotIn("--allow-downgrade", argv)

        code, err, argv = self.install(self.unit("0.6.1", False), prefix)
        self.assertEqual(code, 0, err)
        self.assertNotIn("replacing", err)

    def test_a_unit_that_carries_the_check_decides_for_itself(self):
        unit, prefix = self.unit("0.5.0", True), self.prefix("0.6.0")
        code, err, argv = self.install(unit, prefix)
        self.assertEqual(code, 0, err)
        self.assertNotIn("newer than", err)  # the script left the refusal to the unit
        self.assertNotIn("--allow-downgrade", argv)

        code, err, argv = self.install(unit, prefix, "--allow-downgrade")
        self.assertEqual(code, 0, err)
        self.assertNotIn("replacing", err)
        self.assertIn("--allow-downgrade", argv)

    def test_a_fresh_prefix_has_nothing_to_compare(self):
        prefix = self.tmp / "opt" / "fresh"
        code, err, argv = self.install(self.unit("0.5.0", False), prefix)
        self.assertEqual(code, 0, err)
        self.assertEqual(argv[:4], ["install", "--prefix", str(prefix), "--upgrade"])

    def test_a_unit_named_on_the_command_line_hands_no_source_to_the_installer(self):
        code, err, argv = self.install(self.unit("0.8.0", True, sources=True), self.prefix(None))
        self.assertEqual(code, 0, err)
        self.assertNotIn("--release-base", argv)
        self.assertNotIn("--checkout", argv)

    def archive(self, unit, name):
        path = self.tmp / f"{name}.tar.gz"
        with tarfile.open(path, "w:gz") as tar:
            tar.add(unit, arcname=name)
        return path

    def test_an_archive_named_with_a_release_base_hands_that_base_to_the_unit(self):
        cloudbase = "https://metacode.metask-ai.com/metacodes"
        for sources in (True, False):
            with self.subTest(sources=sources):
                archive = self.archive(self.unit("0.8.0", True, sources=sources), f"metacodes-0.8.0-x86_64-linux-gnu-{sources}")
                code, err, argv = self.install(archive, self.prefix(None), "--release-base", cloudbase + "/")
                self.assertEqual(code, 0, err)
                self.assertEqual(argv[:4], ["install", "--prefix", str(self.tmp / "opt" / "metacodes"), "--upgrade"])
                if sources:
                    self.assertEqual(argv[argv.index("--release-base") + 1], cloudbase)
                else:
                    self.assertNotIn("--release-base", argv)
                self.assertNotIn("--checkout", argv)

    def test_a_published_release_given_a_base_hands_that_base_to_the_unit(self):
        # Any host with a release does; this one is fixed so the test runs on
        # every POSIX machine (the next test covers the others).
        host = self.host("Linux", "x86_64")
        for sources in (True, False):
            with self.subTest(sources=sources), ReleaseMirror(self, "0.8.0", "x86_64-linux-gnu", sources) as mirror:
                code, err, argv = self.install(None, self.prefix(None), "--release-base", mirror.base + "/", host=host)
                self.assertEqual(code, 0, err)
                self.assertEqual(argv[:4], ["install", "--prefix", str(self.tmp / "opt" / "metacodes"), "--upgrade"])
                if sources:
                    # The trailing slash is install.sh's to drop, as always.
                    self.assertEqual(argv[argv.index("--release-base") + 1], mirror.base)
                else:
                    self.assertNotIn("--release-base", argv)  # it would reject it as unknown
                self.assertTrue(mirror.served("/latest"))

    def test_a_published_release_without_a_base_hands_no_base_to_the_unit(self):
        github = "https://github.com/metask-ai/metacodes/releases"
        for sources in (True, False):
            with self.subTest(sources=sources), ReleaseMirror(self, "0.8.0", "x86_64-linux-gnu", sources) as mirror:
                host = Path(self.host("Linux", "x86_64"))
                shim = host / "curl"
                shim.write_text(
                    f"#!{sys.executable}\n"
                    "import os, sys\n"
                    f"args = [a.replace({github!r}, {mirror.base!r}, 1) if a.startswith({github!r}) else a for a in sys.argv[1:]]\n"
                    f"os.execv({shutil.which('curl')!r}, [{shutil.which('curl')!r}, *args])\n",
                    encoding="utf-8",
                )
                shim.chmod(0o755)
                code, err, argv = self.install(None, self.prefix(None), host=host)
                self.assertEqual(code, 0, err)
                self.assertEqual(argv[:4], ["install", "--prefix", str(self.tmp / "opt" / "metacodes"), "--upgrade"])
                self.assertNotIn("--release-base", argv)
                self.assertTrue(mirror.served("/latest"))

    def test_a_published_release_is_the_archive_of_the_hosts_target(self):
        """host_target (#307): the mirror's release holds only the expected
        target's archive, so any other pick fails its download."""
        cases = (
            ("Darwin", "arm64", None, "aarch64-macos"),
            ("Darwin", "x86_64", "0", "x86_64-macos"),
            ("Darwin", "x86_64", None, "x86_64-macos"),  # no sysctl.proc_translated (before macOS 11)
            ("Darwin", "x86_64", "1", "aarch64-macos"),  # a Rosetta shell on Apple Silicon
            ("Linux", "x86_64", None, "x86_64-linux-gnu"),
            ("Linux", "aarch64", None, "aarch64-linux-gnu"),
            ("Linux", "arm64", None, "aarch64-linux-gnu"),
        )
        for system, machine, translated, target in cases:
            with self.subTest(system=system, machine=machine, translated=translated), \
                    ReleaseMirror(self, "0.8.0", target, True) as mirror:
                code, err, argv = self.install(None, self.prefix(None), "--release-base", mirror.base, "--version", "0.8.0",
                                               host=self.host(system, machine, translated))
                self.assertEqual(code, 0, err)
                self.assertIn("install.sh: downloading metacodes 0.8.0...", err)
                self.assertNotIn(mirror.base, err)
                self.assertTrue(mirror.served(f"/download/0.8.0/metacodes-0.8.0-{target}.tar.gz"))
                self.assertIsNotNone(argv)

    def tar_reporting(self, version_line):
        host = self.host("Linux", "x86_64")
        (host / "tar").write_text(
            f'#!/bin/sh\nif [ "$1" = --version ]; then echo "{version_line}"; exit 0; fi\nexec {shutil.which("tar")} "$@"\n',
            encoding="utf-8",
        )
        (host / "tar").chmod(0o755)
        return host

    def test_a_release_with_a_tar_xz_is_taken_as_tar_xz_where_xz_unpacks_and_as_tar_gz_elsewhere(self):
        real_tar = subprocess.run(["tar", "--version"], capture_output=True, text=True, check=False).stdout
        cases = [("no xz, tar without liblzma", "tar (GNU tar) 1.35", False, "tar.gz")]
        if shutil.which("xz"):
            cases.append(("an xz command", "tar (GNU tar) 1.35", True, "tar.xz"))
        if "liblzma" in real_tar:
            cases.append(("no xz, a tar built with liblzma", real_tar.splitlines()[0], False, "tar.xz"))
        for label, version_line, keep_xz, picked in cases:
            with self.subTest(label), ReleaseMirror(self, "0.8.0", "x86_64-linux-gnu", True, xz=True) as mirror:
                host = self.tar_reporting(version_line)
                env = {} if keep_xz else {"PATH": f"{host}{os.pathsep}{self.path_without('xz')}"}
                code, err, argv = self.install(None, self.prefix(None), "--release-base", mirror.base, "--version", "0.8.0",
                                               host=host, env=env)
                self.assertEqual(code, 0, err)
                self.assertIsNotNone(argv)
                other = "tar.gz" if picked == "tar.xz" else "tar.xz"
                self.assertTrue(mirror.served(f"/download/0.8.0/metacodes-0.8.0-x86_64-linux-gnu.{picked}"), mirror.requests)
                self.assertFalse(mirror.served(f"/download/0.8.0/metacodes-0.8.0-x86_64-linux-gnu.{other}"), mirror.requests)

    def test_a_tar_xz_named_on_the_command_line_installs(self):
        if not shutil.which("xz"):
            self.skipTest("no xz command on this host")
        unit = self.unit("0.8.0", True, sources=True)
        archive = self.tmp / "metacodes-0.8.0-x86_64-linux-gnu.tar.xz"
        with tarfile.open(archive, "w:xz") as tar:
            tar.add(unit, arcname="metacodes-0.8.0-x86_64-linux-gnu")
        code, err, argv = self.install(archive, self.prefix(None))
        self.assertEqual(code, 0, err)
        self.assertEqual(argv[:4], ["install", "--prefix", str(self.tmp / "opt" / "metacodes"), "--upgrade"])

    def test_a_tar_xz_on_a_host_that_cannot_unpack_it_is_refused_in_plain_words(self):
        unit = self.unit("0.8.0", True, sources=True)
        archive = self.tmp / "metacodes-0.8.0-x86_64-linux-gnu.tar.xz"
        with tarfile.open(archive, "w:xz") as tar:
            tar.add(unit, arcname="metacodes-0.8.0-x86_64-linux-gnu")
        host = self.tar_reporting("tar (GNU tar) 1.35")
        code, err, argv = self.install(archive, self.prefix(None), host=host,
                                       env={"PATH": f"{host}{os.pathsep}{self.path_without('xz')}"})
        self.assertNotEqual(code, 0)
        self.assertIn("cannot unpack .tar.xz", err)
        self.assertIsNone(argv)

    def failing_after(self, tool, real_argv_prefix):
        host = Path(tempfile.mkdtemp(dir=self.tmp, prefix="failing-"))
        real = shutil.which(tool)
        (host / tool).write_text(
            f'#!/bin/sh\nif [ "$1" = {real_argv_prefix} ]; then {real} "$@"; exit 1; fi\nexec {real} "$@"\n',
            encoding="utf-8",
        )
        (host / tool).chmod(0o755)
        return host

    def shells_with_bash(self):
        shells = posix_shells()
        if not any(os.path.basename(os.path.realpath(shell)) == "bash" for shell in shells) and shutil.which("bash"):
            shells.append(shutil.which("bash"))
        return shells

    def test_an_xz_that_fails_stops_the_install_in_every_shell(self):
        if not shutil.which("xz"):
            self.skipTest("no xz command on this host")
        unit = self.unit("0.8.0", True, sources=True)
        archive = self.tmp / "metacodes-0.8.0-x86_64-linux-gnu.tar.xz"
        with tarfile.open(archive, "w:xz") as tar:
            tar.add(unit, arcname="metacodes-0.8.0-x86_64-linux-gnu")
        host = self.failing_after("xz", "-dc")
        for shell in self.shells_with_bash():
            with self.subTest(shell=shell):
                code, err, argv = self.install(archive, self.prefix(None), shell=shell, host=host)
                self.assertNotEqual(code, 0)
                self.assertIn("could not decompress it", err)
                self.assertIsNone(argv)

    def test_a_tar_that_fails_on_a_tar_gz_stops_the_install_in_every_shell(self):
        archive = self.archive(self.unit("0.8.0", True, sources=True), "metacodes-0.8.0-x86_64-linux-gnu")
        host = self.failing_after("tar", "-xzf")
        for shell in self.shells_with_bash():
            with self.subTest(shell=shell):
                code, err, argv = self.install(archive, self.prefix(None), shell=shell, host=host)
                self.assertNotEqual(code, 0)
                self.assertIn("could not unpack it", err)
                self.assertIsNone(argv)

    def test_a_host_without_a_release_is_refused_before_any_download(self):
        for system, machine in (("Linux", "riscv64"), ("Linux", "armv7l"), ("FreeBSD", "amd64")):
            with self.subTest(system=system, machine=machine), \
                    ReleaseMirror(self, "0.8.0", "x86_64-linux-gnu", True) as mirror:
                code, err, argv = self.install(None, self.prefix(None), "--release-base", mirror.base, "--version", "0.8.0",
                                               host=self.host(system, machine))
                self.assertNotEqual(code, 0)
                self.assertIn(f"no metacodes release is built for {system} {machine}", err)
                self.assertEqual(mirror.requests, [])
                self.assertIsNone(argv)

    def test_a_published_release_draws_a_progress_bar_for_its_archive_only_on_a_terminal(self):
        host = self.host("Linux", "x86_64")
        calls = self.tmp / "curl-calls"
        real = shutil.which("curl")
        (host / "curl").write_text(
            f"#!{sys.executable}\n"
            "import os, sys\n"
            f"with open({str(calls)!r}, 'a') as log:\n"
            "    log.write(' '.join(sys.argv[1:]) + '\\n')\n"
            f"os.execv({real!r}, [{real!r}, *sys.argv[1:]])\n",
            encoding="utf-8",
        )
        (host / "curl").chmod(0o755)
        with ReleaseMirror(self, "0.8.0", "x86_64-linux-gnu", True) as mirror:
            for terminal in (False, True):
                with self.subTest(terminal=terminal):
                    if calls.exists():
                        calls.unlink()
                    code, err, argv = self.install(None, self.prefix(None), "--release-base", mirror.base, "--version", "0.8.0",
                                                   host=host, terminal=terminal)
                    self.assertEqual(code, 0, err)
                    self.assertIsNotNone(argv)
                    lines = calls.read_text(encoding="utf-8").splitlines()
                    archive = [line for line in lines if line.endswith("/download/0.8.0/metacodes-0.8.0-x86_64-linux-gnu.tar.gz")]
                    sums = [line for line in lines if line.endswith("/download/0.8.0/metacodes-0.8.0-SHA256SUMS")]
                    self.assertEqual((len(archive), len(sums)), (1, 1), lines)
                    self.assertNotIn("--progress-bar", sums[0])
                    self.assertIn("-fsSL", sums[0])
                    if terminal:
                        self.assertIn("--progress-bar", archive[0])
                        self.assertNotIn("-fsSL", archive[0])
                        self.assertIn("100.0%", err)
                    else:
                        self.assertNotIn("--progress-bar", archive[0])
                        self.assertEqual(err.splitlines(), ["install.sh: downloading metacodes 0.8.0..."])

    def test_a_release_install_keeps_its_technical_notes_for_verbose(self):
        (self.tmp / "home" / ".metacodes").mkdir()
        (self.tmp / "home" / ".metacodes" / "auth.json").write_text("{}", encoding="utf-8")
        host = self.host("Linux", "x86_64")
        with ReleaseMirror(self, "0.8.0", "x86_64-linux-gnu", True) as mirror:
            code, err, argv = self.install(None, self.prefix("0.7.0"), "--release-base", mirror.base, host=host)
            self.assertEqual(code, 0, err)
            self.assertEqual(err.splitlines(), ["install.sh: downloading metacodes 0.8.0..."])
            self.assertNotIn("--verbose", argv)

            code, err, argv = self.install(None, self.prefix("0.7.0"), "--release-base", mirror.base, "--verbose", host=host)
            self.assertEqual(code, 0, err)
            self.assertIn(f"install.sh: metacodes 0.8.0 for x86_64-linux-gnu from {mirror.base}", err)
            self.assertIn("this install keeps its own state in", err)

    def checkout(self, tui=False, cargo=False):
        checkout = Path(tempfile.mkdtemp(dir=self.tmp, prefix="checkout-"))
        for rel in ("build.zig", "release/manifest_contract.zig"):
            (checkout / rel).parent.mkdir(parents=True, exist_ok=True)
            (checkout / rel).write_text("// fixture\n", encoding="utf-8")
        (checkout / "build.zig.zon").write_text('.{ .version = "0.9.0-dev" }\n', encoding="utf-8")
        (checkout / "scripts").mkdir()
        (checkout / "scripts" / "kernel_pins.py").write_text(
            'import os, pathlib, sys\n'
            'record = pathlib.Path(os.environ["STUB_RECORD"])\n'
            'name = "kernel_pins-archive" if "--archive" in sys.argv else "kernel_pins"\n'
            '(record / name).write_text("\\n".join(sys.argv[1:]) + "\\n", encoding="utf-8")\n'
            'if "--archive" in sys.argv:\n'
            '    print("-Dlean-kernel-sha256=lean-pin -Dlean-kernel-archive-name=lean.tar.xz -Dlean-kernel-archive-sha256=arc-pin -Dlean-kernel-archive-bytes=12")\n'
            'else:\n'
            '    print("-Dlean-kernel-sha256=lean-pin")\n',
            encoding="utf-8",
        )
        (checkout / "scripts" / "release_version.py").write_text(
            'print("0.9.0-dev+0123456789ab")\n', encoding="utf-8"
        )
        (checkout / "scripts" / "release_archive.py").write_text(
            'import pathlib, sys\n'
            'out = pathlib.Path(sys.argv[sys.argv.index("lean-kernel") + 2])\n'
            'version = sys.argv[sys.argv.index("--version") + 1]\n'
            'target = sys.argv[sys.argv.index("--target-id") + 1]\n'
            'out.mkdir(parents=True, exist_ok=True)\n'
            '(out / f"metacodes-lean-kernel-{version}-{target}.tar.xz").write_bytes(b"lean-archive")\n',
            encoding="utf-8",
        )
        if tui:
            release_build = checkout / "apps" / "cli" / "tui-rs" / "scripts" / "release-build.sh"
            release_build.parent.mkdir(parents=True)
            release_build.write_text(
                "#!/bin/sh\n"
                'printf \'%s\\n\' "$@" "$METACODES_TUI_WORK" > "$STUB_RECORD/release-build"\n'
                'if [ "$1" != --staticlib ]; then exit 9; fi\n'
                'cargo rustc --lib --crate-type=staticlib --release --locked --features kernel --target "$2" || exit $?\n'
                'mkdir -p "$4" && : > "$4/libmetacodes_tui.a" && : > "$4/metacodes-tui-NOTICES.md"\n',
                encoding="utf-8",
            )
        tools = Path(tempfile.mkdtemp(dir=self.tmp, prefix="tools-"))
        (tools / "zig").write_text(
            "#!/bin/sh\n"
            'step=$2; prefix=""; tui_lib=""; tui_notices=""; archives=""; target=""\n'
            'printf \'%s\\n\' "$@" > "$STUB_RECORD/zig-$step"\n'
            'for arg in "$@"; do case "$arg" in\n'
            '  -Dtui-lib=*) tui_lib=${arg#-Dtui-lib=} ;;\n'
            '  -Dtui-notices=*) tui_notices=${arg#-Dtui-notices=} ;;\n'
            '  -Dagentcore-archive-dir=*) archives=${arg#-Dagentcore-archive-dir=} ;;\n'
            '  -Dtarget=*) target=${arg#-Dtarget=} ;;\n'
            'esac; done\n'
            'while [ $# -gt 0 ]; do if [ "$1" = --prefix ]; then prefix=$2; fi; shift; done\n'
            'lean_rel=libexec/metacodes/metacodes-lean-kernel\n'
            'if [ "$step" = kernels:stage ]; then mkdir -p "$prefix/libexec/metacodes" && : > "$prefix/$lean_rel"; fi\n'
            'if [ "$step" = release:verify ] && [ -e "$prefix/$lean_rel" ]; then echo "check 1 (files): file not named by the manifest: $lean_rel" >&2; exit 1; fi\n'
            'i=1; while [ $i -le 100 ]; do echo "$step output line $i"; i=$((i + 1)); done\n'
            'echo "$step diagnostic" >&2\n'
            '[ "$step" != "$STUB_FAIL_STEP" ] || exit 7\n'
            'if [ "$step" = agentcore:archive ]; then\n'
            '  mkdir -p "$prefix/agentcore/fixture-bundle/sdk" && : > "$prefix/agentcore/fixture-bundle/sdk/manifest.json"\n'
            '  tar -czf "$archives/metask-agentcore-0.9.0-$target.tar.gz" -C "$prefix/agentcore/fixture-bundle" sdk\n'
            'fi\n'
            'if [ "$step" = release:verify ]; then mkdir -p "$prefix" && cp -R "$STUB_UNIT/." "$prefix"; fi\n'
            'if [ "$step" = release:verify ] && [ -n "$tui_lib" ] && [ -n "$tui_notices" ]; then mkdir -p "$prefix/share/licenses" && cp "$tui_notices" "$prefix/share/licenses/metacodes-tui-NOTICES.md"; fi\n',
            encoding="utf-8",
        )
        (tools / "lake").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        names = ["zig", "lake"]
        if cargo:
            (tools / "cargo").write_text(
                "#!/bin/sh\n"
                'printf \'%s\\n\' "$@" > "$STUB_RECORD/cargo"\n'
                'echo "cargo output line"\n'
                '[ "$STUB_FAIL_STEP" != cargo ] || exit 7\n',
                encoding="utf-8",
            )
            names.append("cargo")
        for name in names:
            (tools / name).chmod(0o755)
        return checkout, tools

    def path_without(self, name):
        entries = []
        for entry in os.environ.get("PATH", os.defpath).split(os.pathsep):
            if not entry or not os.access(os.path.join(entry, name), os.X_OK):
                entries.append(entry)
                continue
            shadow = Path(tempfile.mkdtemp(dir=self.tmp, prefix="path-"))
            for item in os.listdir(entry):
                if item != name:
                    os.symlink(os.path.join(entry, item), shadow / item)
            entries.append(str(shadow))
        return os.pathsep.join(entries)

    def dev_install(self, *options, fail_step="", shell="/bin/sh", verbose_unit=True):
        code, err, argv, checkout, _ = self.dev_build(*options, fail_step=fail_step, shell=shell, verbose_unit=verbose_unit)
        return code, err, argv, checkout / "zig-out" / "dev-unit.log"

    def dev_build(
        self, *options, tui=False, cargo=False, host=None, fail_step="", shell="/bin/sh", verbose_unit=True, fixture=None, sdk=False
    ):
        checkout, tools = fixture or self.checkout(tui=tui, cargo=cargo)
        if host:
            self.host(*host, directory=tools)
        unit = self.unit("0.9.0-dev", True, sources=True, verbose=verbose_unit)
        record = Path(tempfile.mkdtemp(dir=self.tmp, prefix="record-"))
        env = {"STUB_UNIT": str(unit), "STUB_FAIL_STEP": fail_step, "STUB_RECORD": str(record)}
        if tui and not cargo:
            env["PATH"] = f"{tools}{os.pathsep}{self.path_without('cargo')}"
        code, err, argv = self.install(
            None, self.tmp / "opt" / "dev", "--source", str(checkout), *options, shell=shell, host=tools, env=env, sdk=sdk,
        )
        recorded = {entry.name: entry.read_text(encoding="utf-8").splitlines() for entry in record.iterdir()}
        return code, err, argv, checkout, recorded

    def sdk_bundle(self):
        bundle = Path(tempfile.mkdtemp(dir=self.tmp, prefix="sdk-"))
        (bundle / "manifest.json").write_text('{"name": "agentcore", "files": []}\n', encoding="utf-8")
        return bundle

    def test_an_install_without_an_sdk_asks_a_unit_that_knows_how_to_drop_the_one_left_behind(self):
        prefix = self.prefix("0.6.0")
        for shell in posix_shells():
            with self.subTest(shell=shell):
                code, err, argv = self.install(self.unit("0.7.0", True, drops_sdk=True), prefix, shell=shell)
                self.assertEqual(code, 0, err)
                self.assertIn("--no-sdk", argv)
                self.assertNotIn("--sdk", argv)
        code, err, argv = self.install(self.unit("0.7.0", True), prefix)
        self.assertEqual(code, 0, err)
        self.assertNotIn("--no-sdk", argv)
        bundle = self.sdk_bundle()
        code, err, argv = self.install(self.unit("0.7.0", True, drops_sdk=True), prefix, "--sdk", str(bundle), sdk=True)
        self.assertEqual(code, 0, err)
        self.assertEqual(argv[argv.index("--sdk") + 1], str(bundle))
        self.assertNotIn("--no-sdk", argv)

    def test_a_dev_build_installs_the_sdk_only_when_asked(self):
        code, err, argv, _, recorded = self.dev_build(sdk=True)
        self.assertEqual(code, 0, err)
        self.assertNotIn("zig-agentcore:archive", recorded)
        self.assertNotIn("--sdk", argv)
        code, err, argv, _, recorded = self.dev_build("--with-sdk", sdk=True)
        self.assertEqual(code, 0, err)
        self.assertIn("zig-agentcore:archive", recorded)
        self.assertIn("--sdk", argv)
        code, err, argv, _, recorded = self.dev_build("--with-sdk", "--no-sdk", sdk=True)
        self.assertEqual(code, 0, err)
        self.assertNotIn("zig-agentcore:archive", recorded)
        self.assertNotIn("--sdk", argv)
        bundle = self.sdk_bundle()
        code, err, argv, _, recorded = self.dev_build("--sdk", str(bundle), sdk=True)
        self.assertEqual(code, 0, err)
        self.assertNotIn("zig-agentcore:archive", recorded)
        self.assertEqual(argv[argv.index("--sdk") + 1], str(bundle))

    def test_help_names_the_sdk_options(self):
        completed = subprocess.run(["/bin/sh", str(INSTALL_SH), "--help"], capture_output=True, text=True, check=False)
        self.assertEqual(completed.returncode, 0, completed.stderr)
        for option in ("--sdk ARCHIVE|DIR", "--with-sdk", "--no-sdk"):
            self.assertIn(option, completed.stdout)

    def test_a_dev_build_writes_its_output_to_a_log_and_prints_one_line_a_step(self):
        for shell in posix_shells():
            with self.subTest(shell=shell):
                code, err, argv, log = self.dev_install(shell=shell)
                self.assertEqual(code, 0, err)
                self.assertIn("install.sh: building the Lean kernels...", err)
                self.assertIn("install.sh: building and verifying metacodes...", err)
                self.assertIn(f"build log: {log}", err)
                self.assertNotIn("output line", err)
                self.assertNotIn("diagnostic", err)
                self.assertLessEqual(len(err.splitlines()), 5, err)
                written = log.read_text(encoding="utf-8").splitlines()
                self.assertIn("kernels:stage output line 100", written)
                self.assertIn("release:verify diagnostic", written)
                self.assertIn("--checkout", argv)
                self.assertNotIn("--verbose", argv)

    def test_a_dev_build_stages_the_lean_kernel_outside_the_unit_it_verifies(self):
        code, err, argv, checkout, recorded = self.dev_build()
        self.assertEqual(code, 0, err)
        self.assertIsNotNone(argv)
        unit_dir = checkout / "zig-out" / "dev-unit"
        lean_prefix = checkout / "zig-out" / "dev-unit-lean"
        stage = recorded["zig-kernels:stage"]
        verify = recorded["zig-release:verify"]
        self.assertEqual(stage[stage.index("--prefix") + 1], str(lean_prefix))
        self.assertEqual(verify[verify.index("--prefix") + 1], str(unit_dir))
        self.assertTrue((lean_prefix / "libexec" / "metacodes" / "metacodes-lean-kernel").is_file())
        self.assertFalse((unit_dir / "libexec" / "metacodes" / "metacodes-lean-kernel").exists())
        self.assertEqual(recorded["kernel_pins"][0], str(lean_prefix))
        self.assertEqual(recorded["kernel_pins-archive"][0], str(lean_prefix))
        archive = recorded["kernel_pins-archive"][recorded["kernel_pins-archive"].index("--archive") + 1]
        self.assertTrue(Path(archive).name.startswith("metacodes-lean-kernel-0.9.0-dev+0123456789ab-"))
        self.assertIn("-Dlean-kernel-archive-name=lean.tar.xz", verify)
        prefix = argv[argv.index("--prefix") + 1]
        self.assertIn(f"install.sh: the Lean kernel is not installed; to add it, run: {prefix}/bin/metacodes lean install --from {lean_prefix}", err)

    def test_a_failed_dev_build_prints_the_last_40_lines_of_its_log_and_keeps_the_exit_code(self):
        for shell in posix_shells():
            with self.subTest(shell=shell):
                code, err, argv, log = self.dev_install(fail_step="release:verify", shell=shell)
                self.assertEqual(code, 7, err)
                self.assertIsNone(argv)
                lines = err.splitlines()
                self.assertIn("release:verify output line 62", lines)
                self.assertIn("release:verify output line 100", lines)
                self.assertIn("release:verify diagnostic", lines)
                self.assertNotIn("release:verify output line 61", lines)
                self.assertNotIn("kernels:stage output line 100", lines)
                self.assertIn(f"install.sh: building and verifying metacodes failed (exit 7); the last 40 lines of {log}:", lines)
                self.assertIn(f"install.sh: the full build log is {log}", lines)
                self.assertIn("kernels:stage output line 1", log.read_text(encoding="utf-8").splitlines())

    def test_verbose_prints_the_whole_build_and_asks_a_unit_that_knows_it_for_its_full_report(self):
        code, err, argv, log = self.dev_install("--verbose")
        self.assertEqual(code, 0, err)
        lines = err.splitlines()
        self.assertIn("kernels:stage output line 1", lines)
        self.assertIn("release:verify diagnostic", lines)
        self.assertNotIn("build log:", err)
        self.assertFalse(log.exists())
        self.assertIn("--verbose", argv)

        code, err, argv, _ = self.dev_install("--verbose", verbose_unit=False)
        self.assertEqual(code, 0, err)
        self.assertNotIn("--verbose", argv)

    def test_a_dev_build_with_cargo_builds_the_rust_interface_into_the_unit(self):
        for shell in posix_shells():
            with self.subTest(shell=shell):
                code, err, argv, checkout, recorded = self.dev_build(tui=True, cargo=True, host=("Darwin", "arm64"), shell=shell)
                self.assertEqual(code, 0, err)
                tui = checkout / "zig-out" / "dev-unit-tui"
                self.assertEqual(
                    recorded["release-build"],
                    ["--staticlib", "aarch64-apple-darwin", "aarch64-macos.13.0", str(tui), str(tui / "work")],
                )
                self.assertNotIn("zig-agentcore:archive", recorded)
                verify = recorded["zig-release:verify"]
                self.assertIn("-Dlean-kernel-sha256=lean-pin", verify)
                self.assertIn(f"-Dtui-lib={tui / 'libmetacodes_tui.a'}", verify)
                self.assertIn(f"-Dtui-notices={tui / 'metacodes-tui-NOTICES.md'}", verify)
                self.assertEqual(verify[verify.index("--prefix") + 1], str(checkout / "zig-out" / "dev-unit"))
                self.assertTrue((checkout / "zig-out" / "dev-unit" / "share" / "licenses" / "metacodes-tui-NOTICES.md").exists())
                self.assertFalse((checkout / "zig-out" / "dev-unit" / "bin" / "metacodes-tui").exists())
                self.assertIn("--target", recorded["cargo"])
                lines = err.splitlines()
                self.assertIn("install.sh: building the Rust interface...", lines)
                self.assertLess(
                    lines.index("install.sh: building the Rust interface..."),
                    lines.index("install.sh: building and verifying metacodes..."),
                )
                self.assertNotIn("cargo is not on PATH", err)
                self.assertNotIn("cargo output line", err)
                self.assertLessEqual(len(lines), 5, err)
                log = (checkout / "zig-out" / "dev-unit.log").read_text(encoding="utf-8").splitlines()
                self.assertIn("cargo output line", log)
                self.assertIn("--checkout", argv)

    def test_a_dev_build_without_cargo_stops_before_building_anything(self):
        for shell in posix_shells():
            with self.subTest(shell=shell):
                code, err, argv, checkout, recorded = self.dev_build(tui=True, cargo=False, shell=shell)
                self.assertEqual(code, 1, err)
                self.assertEqual(
                    err.splitlines(),
                    [
                        "install.sh: --dev needs cargo on PATH to build the terminal interface; "
                        "install Rust (https://rustup.rs) and rerun"
                    ],
                )
                self.assertEqual(recorded, {})
                self.assertIsNone(argv)
                self.assertFalse((checkout / "zig-out").exists())

    def test_a_checkout_without_the_rust_interface_builds_as_before(self):
        code, err, argv, _, recorded = self.dev_build(tui=False, cargo=True)
        self.assertEqual(code, 0, err)
        self.assertNotIn("Rust interface", err)
        self.assertNotIn("cargo", recorded)
        self.assertFalse([arg for arg in recorded["zig-release:verify"] if arg.startswith("-Dtui-")])
        self.assertIn("--checkout", argv)

    def test_a_rust_build_that_fails_stops_the_install_and_prints_the_end_of_its_log(self):
        for shell in posix_shells():
            with self.subTest(shell=shell):
                code, err, argv, checkout, recorded = self.dev_build(tui=True, cargo=True, fail_step="cargo", shell=shell)
                self.assertEqual(code, 7, err)
                log = checkout / "zig-out" / "dev-unit.log"
                lines = err.splitlines()
                self.assertIn(f"install.sh: building the Rust interface failed (exit 7); the last 40 lines of {log}:", lines)
                self.assertIn("cargo output line", lines)
                self.assertIn(f"install.sh: the full build log is {log}", lines)
                self.assertNotIn("built-in", err)
                self.assertIn("cargo", recorded)
                self.assertNotIn("zig-release:verify", recorded)
                self.assertFalse((checkout / "zig-out" / "dev-unit" / "share" / "licenses" / "metacodes-tui-NOTICES.md").exists())
                self.assertIsNone(argv)

    def test_a_rerun_whose_rust_build_works_installs_and_one_that_fails_installs_nothing(self):
        fixture = self.checkout(tui=True, cargo=True)
        built = fixture[0] / "zig-out" / "dev-unit" / "share" / "licenses" / "metacodes-tui-NOTICES.md"
        for fail_step, present in (("cargo", False), ("", True), ("cargo", False)):
            with self.subTest(fail_step=fail_step):
                code, err, argv, _, recorded = self.dev_build("--dev", tui=True, cargo=True, fail_step=fail_step, fixture=fixture)
                self.assertEqual(code, 0 if present else 7, err)
                self.assertEqual(built.exists(), present)
                self.assertEqual("zig-release:verify" in recorded, present)
                self.assertEqual(argv is not None, present)
                if present:
                    self.assertTrue([arg for arg in recorded["zig-release:verify"] if arg.startswith("-Dtui-")])
                    self.assertIn("--checkout", argv)

    def test_verbose_shows_the_failed_rust_build_and_stops(self):
        code, err, argv, checkout, recorded = self.dev_build("--verbose", tui=True, cargo=True, fail_step="cargo")
        self.assertEqual(code, 7, err)
        lines = err.splitlines()
        self.assertIn("cargo output line", lines)
        self.assertNotIn("built-in", err)
        self.assertFalse((checkout / "zig-out" / "dev-unit.log").exists())
        self.assertNotIn("zig-release:verify", recorded)
        self.assertIsNone(argv)

    def test_a_zig_out_that_is_not_a_directory_of_the_checkout_refuses_the_build(self):
        record = self.tmp / "opt" / "dev" / "etc" / "metacodes" / "install.json"
        record.parent.mkdir(parents=True)
        record.write_text('{\n  "schema_version": "metacodes-install-v1",\n  "version": "0.8.0"\n}\n', encoding="utf-8")
        installed = sorted(str(path) for path in (self.tmp / "opt").rglob("*"))
        for shape, options in (
            ("a symlink", ()),
            ("a symlink", ("--verbose",)),
            ("a symlink to nothing", ()),
            ("a file", ()),
        ):
            with self.subTest(shape=shape, options=options):
                fixture = self.checkout(tui=True, cargo=True)
                zig_out = fixture[0] / "zig-out"
                outside = Path(tempfile.mkdtemp(dir=self.tmp, prefix="outside-"))
                (outside / "dev-unit").mkdir()
                (outside / "dev-unit" / "keep").write_text("kept\n", encoding="utf-8")
                (outside / "dev-unit.log").write_text("kept\n", encoding="utf-8")
                if shape == "a symlink":
                    zig_out.symlink_to(outside, target_is_directory=True)
                elif shape == "a symlink to nothing":
                    zig_out.symlink_to(outside / "absent", target_is_directory=True)
                else:
                    zig_out.write_text("kept\n", encoding="utf-8")
                code, err, argv, _, recorded = self.dev_build(*options, tui=True, cargo=True, fixture=fixture)
                self.assertNotEqual(code, 0, err)
                self.assertEqual(
                    err.splitlines(),
                    [
                        f"install.sh: {zig_out} is not a plain directory of this checkout (it is a symlink or a file), and "
                        "--dev builds into it; make it a plain directory, or remove it, and rerun"
                    ],
                )
                self.assertEqual(recorded, {})
                self.assertIsNone(argv)
                self.assertEqual(
                    sorted(str(path.relative_to(outside)) for path in outside.rglob("*")), ["dev-unit", "dev-unit.log", "dev-unit/keep"]
                )
                self.assertEqual((outside / "dev-unit" / "keep").read_text(encoding="utf-8"), "kept\n")
                self.assertEqual((outside / "dev-unit.log").read_text(encoding="utf-8"), "kept\n")
                self.assertEqual(zig_out.is_symlink(), shape != "a file")
                if shape == "a file":
                    self.assertEqual(zig_out.read_text(encoding="utf-8"), "kept\n")
                self.assertEqual(sorted(str(path) for path in (self.tmp / "opt").rglob("*")), installed)
                self.assertIn('"version": "0.8.0"', record.read_text(encoding="utf-8"))

    def test_a_unit_directory_or_build_log_that_is_a_symlink_is_replaced_and_not_followed(self):
        fixture = self.checkout(tui=True, cargo=True)
        zig_out = fixture[0] / "zig-out"
        outside = Path(tempfile.mkdtemp(dir=self.tmp, prefix="outside-"))
        (outside / "unit").mkdir()
        (outside / "unit" / "keep").write_text("kept\n", encoding="utf-8")
        (outside / "log").write_text("kept\n", encoding="utf-8")
        zig_out.mkdir()
        (zig_out / "dev-unit").symlink_to(outside / "unit", target_is_directory=True)
        (zig_out / "dev-unit.log").symlink_to(outside / "log")
        code, err, argv, _, _ = self.dev_build(tui=True, cargo=True, fixture=fixture)
        self.assertEqual(code, 0, err)
        self.assertEqual(sorted(str(path.relative_to(outside)) for path in outside.rglob("*")), ["log", "unit", "unit/keep"])
        self.assertEqual((outside / "log").read_text(encoding="utf-8"), "kept\n")
        self.assertFalse((zig_out / "dev-unit").is_symlink())
        self.assertFalse((zig_out / "dev-unit.log").is_symlink())
        self.assertIn("--checkout", argv)

    def staged_elsewhere(self, shape, cargo=True):
        checkout, tools = self.checkout(tui=True, cargo=cargo)
        outside = Path(tempfile.mkdtemp(dir=self.tmp, prefix="outside-"))
        stage = checkout / "zig-out" / "dev-unit-tui"
        if shape == "the stage is a symlink":
            (checkout / "zig-out").mkdir()
            stage.symlink_to(outside, target_is_directory=True)
            keep = outside / "sdk" / "keep"
        else:
            (checkout / "zig-out").mkdir()
            stage.write_text("kept\n", encoding="utf-8")
            keep = stage
        if keep != stage:
            keep.parent.mkdir(parents=True)
            keep.write_text("kept\n", encoding="utf-8")
        return (checkout, tools), outside, stage, keep

    def test_a_rust_stage_that_is_not_a_directory_of_the_checkout_is_left_alone(self):
        for shape in ("the stage is a symlink", "the stage is a file"):
            with self.subTest(shape=shape):
                fixture, outside, stage, keep = self.staged_elsewhere(shape)
                code, err, argv, _, recorded = self.dev_build(tui=True, cargo=True, fixture=fixture)
                self.assertEqual(code, 1, err)
                self.assertEqual(keep.read_text(encoding="utf-8"), "kept\n")
                self.assertEqual(
                    err.splitlines(),
                    [
                        f"install.sh: {stage} is not a plain directory of this checkout (it is a symlink or a file), and "
                        "--dev builds the terminal interface into it; make it a plain directory, or remove it, and rerun"
                    ],
                )
                self.assertEqual(recorded, {})
                self.assertIsNone(argv)
                if shape == "the stage is a symlink":
                    self.assertEqual(sorted(str(path.relative_to(outside)) for path in outside.rglob("*")), ["sdk", "sdk/keep"])

    def test_an_sdk_build_never_clears_a_rust_stage_outside_the_checkout(self):
        for cargo in (False, True):
            with self.subTest(cargo=cargo):
                fixture, outside, stage, keep = self.staged_elsewhere("the stage is a symlink", cargo=cargo)
                code, err, argv, _, recorded = self.dev_build("--with-sdk", tui=True, cargo=cargo, fixture=fixture, sdk=True)
                self.assertEqual(code, 1, err)
                self.assertEqual(keep.read_text(encoding="utf-8"), "kept\n")
                self.assertEqual(sorted(str(path.relative_to(outside)) for path in outside.rglob("*")), ["sdk", "sdk/keep"])
                self.assertEqual(recorded, {})
                self.assertIsNone(argv)

    def test_a_dev_build_uses_staticlib_without_staging_an_agentcore_bundle(self):
        fixture = self.checkout(tui=True, cargo=True)
        stage = fixture[0] / "zig-out" / "dev-unit-tui"
        stale = stage / "sdk" / "agentcore" / "zz-earlier-bundle"
        stale.mkdir(parents=True)
        code, err, _, _, recorded = self.dev_build(tui=True, cargo=True, fixture=fixture)
        self.assertEqual(code, 0, err)
        self.assertNotIn("zig-agentcore:archive", recorded)
        self.assertEqual(recorded["release-build"][0], "--staticlib")
        self.assertEqual(recorded["release-build"][3], str(stage))

    def test_a_symlinked_sdk_directory_under_tui_stage_is_left_alone_by_staticlib(self):
        fixture = self.checkout(tui=True, cargo=True)
        stage = fixture[0] / "zig-out" / "dev-unit-tui"
        outside = Path(tempfile.mkdtemp(dir=self.tmp, prefix="outside-"))
        (outside / "keep").write_text("kept\n", encoding="utf-8")
        stage.mkdir(parents=True)
        (stage / "sdk").symlink_to(outside, target_is_directory=True)
        code, err, _, _, recorded = self.dev_build(tui=True, cargo=True, fixture=fixture)
        self.assertEqual(code, 0, err)
        self.assertNotIn("zig-agentcore:archive", recorded)
        self.assertEqual(sorted(path.name for path in outside.iterdir()), ["keep"])
        self.assertEqual(recorded["release-build"][0], "--staticlib")
        self.assertEqual(recorded["release-build"][3], str(stage))

    def test_the_rust_interface_is_built_for_the_targets_release_yml_builds_it_for(self):
        import yaml

        jobs = yaml.safe_load((ROOT / ".github" / "workflows" / "release.yml").read_text(encoding="utf-8"))["jobs"]
        rows = {row["zig_target"]: row for row in jobs["build-posix"]["strategy"]["matrix"]["include"]}
        hosts = {
            "aarch64-macos": ("Darwin", "arm64"),
            "x86_64-macos": ("Darwin", "x86_64", 0),
            "x86_64-linux-gnu": ("Linux", "x86_64"),
            "aarch64-linux-gnu": ("Linux", "aarch64"),
        }
        self.assertEqual(sorted(rows), sorted(hosts))
        for target, host in hosts.items():
            with self.subTest(target=target):
                code, err, _, _, recorded = self.dev_build(tui=True, cargo=True, host=host)
                self.assertEqual(code, 0, err)
                self.assertEqual(recorded["release-build"][:3], ["--staticlib", rows[target]["rust_target"], rows[target]["cli_target"]])
                self.assertNotIn("zig-agentcore:archive", recorded)

    def test_no_link_passes_no_alias_only_when_unit_supports_it(self):
        new_unit = self.unit("0.19.3", guards=True, sources=True, shared_state=True, drops_sdk=True, no_alias=True)
        old_unit = self.unit("0.19.2", guards=True, sources=True, shared_state=True, drops_sdk=True, no_alias=False)
        prefix = self.prefix(None)

        code, err, argv = self.install(new_unit, prefix, "--no-link")
        self.assertEqual(code, 0, err)
        self.assertIn("--no-alias", argv)

        code, err, argv = self.install(old_unit, prefix, "--no-link")
        self.assertEqual(code, 0, err)
        self.assertNotIn("--no-alias", argv)

        link_dir = self.tmp / "home" / ".local" / "bin"
        link_dir.mkdir(parents=True, exist_ok=True)
        argv_file = self.tmp / "argv-linked"
        completed = subprocess.run(
            ["/bin/sh", str(INSTALL_SH), "--no-sdk", "--prefix", str(prefix), "--link", str(link_dir), str(new_unit)],
            env={
                "PATH": os.environ.get("PATH", os.defpath),
                "HOME": str(self.tmp / "home"),
                "STUB_ARGV": str(argv_file),
            },
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=60,
            check=False,
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        linked_argv = argv_file.read_text(encoding="utf-8").splitlines()
        self.assertNotIn("--no-alias", linked_argv)

    def test_existing_launcher_ignores_metacode_alias(self):
        home = self.tmp / "home"
        prefix = self.write_install_record(home / ".local" / "opt" / "metacodes", version="0.19.3")
        link_dir = home / ".local" / "bin"
        link_dir.mkdir(parents=True, exist_ok=True)
        exe_path = f"{prefix.resolve()}/bin/metacodes"
        launcher_text = (
            "#!/bin/sh\n"
            "# metacodes launcher written by `metacodes install`\n"
            'export METACODES_LAUNCHER="$0"\n'
            f"exec '{exe_path}' \"$@\"\n"
        )
        (link_dir / "mc-custom").write_text(launcher_text, encoding="utf-8")
        (link_dir / "metacode").write_text(launcher_text, encoding="utf-8")

        unit = self.unit("0.19.3", guards=True, sources=True, shared_state=True, drops_sdk=True, no_alias=True)
        argv_file = self.tmp / "argv-existing"
        completed = subprocess.run(
            ["/bin/sh", str(INSTALL_SH), "--no-sdk", "--prefix", str(prefix), "--link", str(link_dir), str(unit)],
            env={
                "PATH": os.environ.get("PATH", os.defpath),
                "HOME": str(home),
                "STUB_ARGV": str(argv_file),
            },
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=60,
            check=False,
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        argv = argv_file.read_text(encoding="utf-8").splitlines()
        self.assertIn("--link-name", argv)
        self.assertEqual(argv[argv.index("--link-name") + 1], "mc-custom")

    def test_uninstall_fallback_cleans_metacode_alias_and_restores_proven_legacy(self):
        for shell in posix_shells():
            with self.subTest(shell=shell, case="restore-proven-legacy"):
                case_dir = Path(tempfile.mkdtemp(dir=self.tmp, prefix="fb-restore-"))
                home = case_dir / "home"
                prefix = self.write_install_record(home / ".local" / "opt" / "metacodes", version="0.19.3")
                link_dir = home / ".local" / "bin"
                link_dir.mkdir(parents=True, exist_ok=True)
                data_dir = case_dir / "metacode-data"
                data_dir.mkdir(parents=True, exist_ok=True)
                exe_path = f"{prefix.resolve()}/bin/metacodes"
                launcher_text = (
                    "#!/bin/sh\n"
                    "# metacodes launcher written by `metacodes install`\n"
                    f"exec '{exe_path}' \"$@\"\n"
                )
                (link_dir / "metacodes").write_text(launcher_text, encoding="utf-8")
                (link_dir / "metacode").write_text(launcher_text, encoding="utf-8")
                legacy_bytes = b"\x7fELF\x00\x01binary\"format\":\"metacode-distribution-identity-v1\",\"product_version\":\"0.2.33\"\x00end"
                (link_dir / "metacode-legacy").write_bytes(legacy_bytes)
                (data_dir / "install.json").write_text(
                    f'{{"source":"website-install-script","install_dir":"{link_dir.resolve()}","installed_version":"0.2.33"}}\n',
                    encoding="utf-8",
                )

                completed = subprocess.run(
                    [shell, str(INSTALL_SH), "--uninstall", "--prefix", str(prefix)],
                    env={
                        "PATH": os.environ.get("PATH", os.defpath),
                        "HOME": str(home),
                        "METACODE_DATA_DIR": str(data_dir),
                    },
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                    timeout=60,
                    check=False,
                )
                self.assertEqual(completed.returncode, 0, completed.stderr)
                self.assertFalse(prefix.exists())
                self.assertFalse((link_dir / "metacodes").exists())
                self.assertFalse((link_dir / "metacode-legacy").exists())
                self.assertEqual((link_dir / "metacode").read_bytes(), legacy_bytes)
                self.assertIn("restored", completed.stderr)

            with self.subTest(shell=shell, case="no-record-leaves-legacy"):
                case_dir = Path(tempfile.mkdtemp(dir=self.tmp, prefix="fb-norec-"))
                home = case_dir / "home"
                prefix = self.write_install_record(home / ".local" / "opt" / "metacodes", version="0.19.3")
                link_dir = home / ".local" / "bin"
                link_dir.mkdir(parents=True, exist_ok=True)
                data_dir = case_dir / "metacode-data"
                data_dir.mkdir(parents=True, exist_ok=True)
                exe_path = f"{prefix.resolve()}/bin/metacodes"
                launcher_text = (
                    "#!/bin/sh\n"
                    "# metacodes launcher written by `metacodes install`\n"
                    f"exec '{exe_path}' \"$@\"\n"
                )
                (link_dir / "metacodes").write_text(launcher_text, encoding="utf-8")
                (link_dir / "metacode").write_text(launcher_text, encoding="utf-8")
                (link_dir / "metacode-legacy").write_bytes(b"old-binary")

                completed = subprocess.run(
                    [shell, str(INSTALL_SH), "--uninstall", "--prefix", str(prefix)],
                    env={
                        "PATH": os.environ.get("PATH", os.defpath),
                        "HOME": str(home),
                        "METACODE_DATA_DIR": str(data_dir),
                    },
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                    timeout=60,
                    check=False,
                )
                self.assertEqual(completed.returncode, 0, completed.stderr)
                self.assertFalse((link_dir / "metacode").exists())
                self.assertEqual((link_dir / "metacode-legacy").read_bytes(), b"old-binary")
                self.assertIn("metacode-legacy", completed.stderr)

            with self.subTest(shell=shell, case="foreign-and-versioned"):
                case_dir = Path(tempfile.mkdtemp(dir=self.tmp, prefix="fb-foreign-"))
                home = case_dir / "home"
                prefix = self.write_install_record(home / ".local" / "opt" / "metacodes", version="0.19.3")
                link_dir = home / ".local" / "bin"
                link_dir.mkdir(parents=True, exist_ok=True)
                (link_dir / "metacode").write_text("#!/bin/sh\necho third-party\n", encoding="utf-8")

                completed = subprocess.run(
                    [shell, str(INSTALL_SH), "--uninstall", "--prefix", str(prefix)],
                    env={
                        "PATH": os.environ.get("PATH", os.defpath),
                        "HOME": str(home),
                        "METACODE_DATA_DIR": str(case_dir / "empty-data"),
                    },
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                    timeout=60,
                    check=False,
                )
                self.assertEqual(completed.returncode, 0, completed.stderr)
                self.assertEqual((link_dir / "metacode").read_text(encoding="utf-8"), "#!/bin/sh\necho third-party\n")

            with self.subTest(shell=shell, case="symlink-and-versioned-backup"):
                case_dir = Path(tempfile.mkdtemp(dir=self.tmp, prefix="fb-ver-"))
                home = case_dir / "home"
                prefix = self.write_install_record(home / ".local" / "opt" / "metacodes", version="0.19.3")
                link_dir = home / ".local" / "bin"
                link_dir.mkdir(parents=True, exist_ok=True)
                data_dir = case_dir / "metacode-data"
                data_dir.mkdir(parents=True, exist_ok=True)
                exe_path = f"{prefix.resolve()}/bin/metacodes"
                launcher_text = (
                    "#!/bin/sh\n"
                    "# metacodes launcher written by `metacodes install`\n"
                    f"exec '{exe_path}' \"$@\"\n"
                )
                (link_dir / "metacodes").write_text(launcher_text, encoding="utf-8")
                (link_dir / "metacode").write_text(launcher_text, encoding="utf-8")
                (link_dir / "metacode-legacy").write_bytes(b"unrelated-legacy")
                ver_bytes = b"\x7fELF\x00\"format\":\"metacode-distribution-identity-v1\",\"product_version\":\"0.2.33\"\x00"
                (link_dir / "metacode-legacy-0.2.33").write_bytes(ver_bytes)
                (data_dir / "install.json").write_text(
                    f'{{"source":"website-install-script","install_dir":"{link_dir.resolve()}","installed_version":"0.2.33"}}\n',
                    encoding="utf-8",
                )

                completed = subprocess.run(
                    [shell, str(INSTALL_SH), "--uninstall", "--prefix", str(prefix)],
                    env={
                        "PATH": os.environ.get("PATH", os.defpath),
                        "HOME": str(home),
                        "METACODE_DATA_DIR": str(data_dir),
                    },
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                    timeout=60,
                    check=False,
                )
                self.assertEqual(completed.returncode, 0, completed.stderr)
                self.assertFalse((link_dir / "metacode-legacy-0.2.33").exists())
                self.assertEqual((link_dir / "metacode").read_bytes(), ver_bytes)

            with self.subTest(shell=shell, case="symlink-metacode-left-alone"):
                case_dir = Path(tempfile.mkdtemp(dir=self.tmp, prefix="fb-sym-"))
                home = case_dir / "home"
                prefix = self.write_install_record(home / ".local" / "opt" / "metacodes", version="0.19.3")
                link_dir = home / ".local" / "bin"
                link_dir.mkdir(parents=True, exist_ok=True)
                target_file = case_dir / "other-tool"
                target_file.write_text("#!/bin/sh\necho keep\n", encoding="utf-8")
                (link_dir / "metacode").symlink_to(target_file)

                completed = subprocess.run(
                    [shell, str(INSTALL_SH), "--uninstall", "--prefix", str(prefix)],
                    env={
                        "PATH": os.environ.get("PATH", os.defpath),
                        "HOME": str(home),
                        "METACODE_DATA_DIR": str(case_dir / "empty-data"),
                    },
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                    timeout=60,
                    check=False,
                )
                self.assertEqual(completed.returncode, 0, completed.stderr)
                self.assertTrue((link_dir / "metacode").is_symlink())
                self.assertEqual((link_dir / "metacode").resolve(), target_file.resolve())


class ReleaseMirror:
    """A loopback copy of the releases page layout: `latest` redirects to
    `tag/<version>`, and `download/<version>/` holds the release's
    SHA256SUMS and the target's archive of a stand-in unit."""

    def __init__(self, test, version, target, sources, xz=False):
        root_name = f"metacodes-{version}-{target}"
        staging = Path(tempfile.mkdtemp(dir=test.tmp, prefix="mirror-"))
        unit = test.unit(version, True, sources=sources, parent=staging)
        self.files = {}
        sums = b""
        for compression in ("gz", "xz") if xz else ("gz",):
            buffer = io.BytesIO()
            with tarfile.open(fileobj=buffer, mode=f"w:{compression}") as archive:
                archive.add(str(unit), arcname=root_name)
            asset = f"{root_name}.tar.{compression}"
            data = buffer.getvalue()
            sums += f"{hashlib.sha256(data).hexdigest()}  {asset}\n".encode()
            self.files[f"/r/download/{version}/{asset}"] = data
        self.files[f"/r/download/{version}/metacodes-{version}-SHA256SUMS"] = sums
        self.version = version
        self.requests = []

    def served(self, suffix):
        return any(path.endswith(suffix) for path in self.requests)

    def __enter__(self):
        mirror = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_HEAD(self):  # noqa: N802 — install.sh asks for `latest` with curl -I
                self.do_GET(head=True)

            def do_GET(self, head=False):  # noqa: N802 (http.server's name)
                mirror.requests.append(self.path)
                if self.path == "/r/latest":
                    self.send_response(302)
                    self.send_header("Location", f"{mirror.base}/tag/{mirror.version}")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                if self.path == f"/r/tag/{mirror.version}":
                    body = b"release page"
                elif self.path in mirror.files:
                    body = mirror.files[self.path]
                else:
                    self.send_error(404)
                    return
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                if not head:
                    self.wfile.write(body)

        class _LoopbackHTTPServer(http.server.ThreadingHTTPServer):
            def server_bind(self):
                socketserver.TCPServer.server_bind(self)
                host, port = self.server_address[:2]
                self.server_name = str(host)
                self.server_port = int(port)

        self.server = _LoopbackHTTPServer(("127.0.0.1", 0), Handler)
        self.base = f"http://127.0.0.1:{self.server.server_address[1]}/r"
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        return self

    def __exit__(self, *exc):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()


def powershell():
    """PowerShell 7 where installed (GitHub's Linux and macOS runners carry
    it), else Windows PowerShell on Windows."""
    for name in ("pwsh", "powershell"):
        found = shutil.which(name)
        if found and (name == "pwsh" or os.name == "nt"):
            return found
    return None


@unittest.skipUnless(powershell(), "no PowerShell on this host")
class InstallPs1Test(unittest.TestCase):
    def test_install_ps1_is_held_to_the_installers_version_order(self):
        text = INSTALL_PS1.read_text(encoding="utf-8")
        function = text.split("# BEGIN version order", 1)[1].split("# END version order", 1)[0]
        cases = order_cases()
        rows = "\n".join(f"@('{a}', '{b}')," for a, b, _ in cases)
        script = function + "\n$cases = @(\n" + rows + "\n$null)\n" + (
            "foreach ($case in $cases) { if ($null -ne $case) { if (Test-OlderVersion $case[0] $case[1]) { 'True' } else { 'False' } } }\n"
        )
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "order.ps1"
            path.write_text(script, encoding="utf-8-sig")
            completed = subprocess.run(
                [powershell(), "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", str(path)],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                timeout=120,
                check=False,
            )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        answers = completed.stdout.split()
        self.assertEqual(len(answers), len(cases), completed.stdout + completed.stderr)
        for (candidate, installed, older), answer in zip(cases, answers):
            with self.subTest(candidate=candidate, installed=installed):
                self.assertEqual(answer, str(older))


    def test_install_ps1_stops_when_the_units_help_crashes_or_prints_nothing_and_accepts_an_older_unit(self):
        text = INSTALL_PS1.read_text(encoding="utf-8")
        match = re.search(r"^function Get-UnitHelp\(.*?^\}$", text, re.S | re.M)
        self.assertIsNotNone(match)
        if os.name == "nt":
            suffix = ".cmd"
            bodies = (
                ("failure", "@echo oops 1>&2\r\n@exit /b 3\r\n"),
                ("empty", "@exit /b 0\r\n"),
                ("older", "@echo usage: metacodes install --prefix ^<dir^> [--upgrade] [--allow-downgrade]\r\n@exit /b 0\r\n"),
            )
        else:
            suffix = ""
            bodies = (
                ("crash", "#!/bin/sh\nkill -SEGV $$\n"),
                ("failure", "#!/bin/sh\necho oops >&2\nexit 3\n"),
                ("empty", "#!/bin/sh\nexit 0\n"),
                ("older", "#!/bin/sh\necho 'usage: metacodes install --prefix <dir> [--upgrade] [--allow-downgrade]'\nexit 0\n"),
            )
        with tempfile.TemporaryDirectory() as directory:
            units = {}
            for name, body in bodies:
                exe = Path(directory) / (name + suffix)
                exe.write_text(body, encoding="utf-8")
                exe.chmod(0o755)
                units[name] = exe
            script = match.group(0) + "\n" + "".join(
                f"try {{ $h = Get-UnitHelp '{exe}'; '{name}: ok ' + ($h -match '--allow-downgrade') }} catch {{ '{name}: ' + $_.Exception.Message }}\n"
                for name, exe in units.items()
            )
            path = Path(directory) / "probe.ps1"
            path.write_text(script, encoding="utf-8-sig")
            completed = subprocess.run(
                [powershell(), "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", str(path)],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                timeout=120,
                check=False,
            )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        lines = {line.split(":", 1)[0]: line for line in completed.stdout.splitlines() if ":" in line}
        for name in [name for name, _ in bodies if name != "older"]:
            self.assertIn("cannot run on this machine", lines[name])
            self.assertIn("nothing was changed", lines[name])
        self.assertIn("exit 0 with no output", lines["empty"])
        self.assertIn("exit code 3", lines["failure"])
        self.assertEqual(lines["older"], "older: ok True")

    @unittest.skipUnless(os.name == "nt", "install.ps1 end-to-end requires Windows")
    def test_install_ps1_nopath_passes_no_path_only_when_supported_and_leaves_user_path_unchanged(self):
        import winreg

        shell = shutil.which("powershell")
        self.assertIsNotNone(shell)
        environ = {name: value for name, value in os.environ.items() if name.upper() != "PSMODULEPATH"}

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            cs = root / "stub.cs"
            cs.write_text(
                "using System;\n"
                "using System.IO;\n"
                "class P {\n"
                "  static int Main(string[] args) {\n"
                "    if (args.Length >= 2 && args[0] == \"install\" && args[1] == \"--help\") {\n"
                "      Console.WriteLine(Environment.GetEnvironmentVariable(\"MC_STUB_HELP\") ?? \"\");\n"
                "      return 0;\n"
                "    }\n"
                "    var outPath = Environment.GetEnvironmentVariable(\"MC_STUB_ARGV\");\n"
                "    File.WriteAllLines(outPath, args);\n"
                "    return 0;\n"
                "  }\n"
                "}\n",
                encoding="utf-8",
            )
            unit = root / "unit"
            (unit / "bin").mkdir(parents=True)
            (unit / "manifest.json").write_text(
                '{"schema_version":2,"vendor":"metask","name":"metacodes-cli","release":{"version":"0.19.3","channel":"pre"}}\n',
                encoding="utf-8",
            )
            exe = unit / "bin" / "metacodes.exe"
            build = subprocess.run(
                [
                    shell,
                    "-NoProfile",
                    "-NonInteractive",
                    "-Command",
                    f"Add-Type -Path '{cs}' -OutputAssembly '{exe}' -OutputType ConsoleApplication",
                ],
                env=environ,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                timeout=60,
                check=False,
            )
            self.assertEqual(build.returncode, 0, build.stderr)

            def read_user_path():
                try:
                    with winreg.OpenKey(winreg.HKEY_CURRENT_USER, "Environment", 0, winreg.KEY_READ) as key:
                        return winreg.QueryValueEx(key, "Path")
                except FileNotFoundError:
                    return None

            before = read_user_path()
            argv_new = root / "argv-new.txt"
            res_new = subprocess.run(
                [
                    shell,
                    "-NoProfile",
                    "-NonInteractive",
                    "-ExecutionPolicy",
                    "Bypass",
                    "-File",
                    str(INSTALL_PS1),
                    "-NoPath",
                    "-Prefix",
                    str(root / "prefix"),
                    str(unit),
                ],
                env={
                    **environ,
                    "MC_STUB_HELP": "usage: metacodes install --prefix <dir> [--upgrade] [--allow-downgrade] [--no-path] [--ensure-path]",
                    "MC_STUB_ARGV": str(argv_new),
                },
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                timeout=60,
                check=False,
            )
            self.assertEqual(res_new.returncode, 0, res_new.stderr)
            args_new = argv_new.read_text(encoding="utf-8").splitlines()
            self.assertIn("--no-path", args_new)
            self.assertNotIn("--ensure-path", args_new)
            self.assertEqual(read_user_path(), before)

            argv_old = root / "argv-old.txt"
            res_old = subprocess.run(
                [
                    shell,
                    "-NoProfile",
                    "-NonInteractive",
                    "-ExecutionPolicy",
                    "Bypass",
                    "-File",
                    str(INSTALL_PS1),
                    "-NoPath",
                    "-Prefix",
                    str(root / "prefix"),
                    str(unit),
                ],
                env={
                    **environ,
                    "MC_STUB_HELP": "usage: metacodes install --prefix <dir> [--upgrade] [--allow-downgrade]",
                    "MC_STUB_ARGV": str(argv_old),
                },
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                timeout=60,
                check=False,
            )
            self.assertEqual(res_old.returncode, 0, res_old.stderr)
            args_old = argv_old.read_text(encoding="utf-8").splitlines()
            self.assertNotIn("--no-path", args_old)
            self.assertNotIn("--ensure-path", args_old)
            self.assertEqual(read_user_path(), before)


if __name__ == "__main__":
    unittest.main()
