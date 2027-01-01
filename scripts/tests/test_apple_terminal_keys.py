from __future__ import annotations

import copy
import io
import json
import os
import plistlib
import shlex
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Sequence
from unittest import mock

from scripts import apple_terminal_keys as probe

SCRIPT = Path(probe.__file__).resolve()
BUILTIN = {"F708": "\x1b[15~", "$F703": "\x1b[1;2C"}
POSIX = os.name == "posix"
SLOW_FAKE_OSASCRIPT_S = 3.0


def archive(objects: List[Any], fmt: Any) -> bytes:
    return plistlib.dumps({"$archiver": "NSKeyedArchiver", "$objects": objects, "$version": 100000}, fmt=fmt)


class ProfileTest(unittest.TestCase):
    def test_a_profile_without_a_key_map_gets_the_builtin_map_and_the_mapping(self) -> None:
        profile = {"name": "Basic", "columnCount": 80}
        changed = probe.with_shift_return(profile, BUILTIN)
        self.assertEqual(changed[probe.KEY_MAP], dict(BUILTIN, **{"$000D": "\x1b\r"}))
        self.assertNotIn(probe.KEY_MAP, profile)
        self.assertEqual(probe.without_shift_return(changed, BUILTIN), profile)

    def test_a_profile_with_its_own_key_map_gains_and_loses_only_the_mapping(self) -> None:
        profile = {"name": "Own", probe.KEY_MAP: {"F708": "x"}}
        changed = probe.with_shift_return(profile, BUILTIN)
        self.assertEqual(changed[probe.KEY_MAP], {"F708": "x", "$000D": "\x1b\r"})
        self.assertTrue(probe.maps_shift_return(changed))
        self.assertEqual(probe.without_shift_return(changed, BUILTIN), profile)

    def test_another_shift_return_mapping_is_refused(self) -> None:
        with self.assertRaisesRegex(probe.ProbeError, "already sends"):
            probe.with_shift_return({probe.KEY_MAP: {"$000D": "\x1b[13;2u"}}, BUILTIN)
        self.assertFalse(probe.maps_shift_return({probe.KEY_MAP: {"$000D": "\x1b[13;2u"}}))
        self.assertFalse(probe.maps_shift_return(None))

    def test_renaming_leaves_the_source_alone(self) -> None:
        source = {"name": "Homebrew", "Font": b"f"}
        self.assertEqual(probe.renamed(source, "copy"), {"name": "copy", "Font": b"f", "type": "Window Settings"})
        self.assertEqual(source, {"name": "Homebrew", "Font": b"f"})

    def test_stored_differences_see_through_a_rewritten_archive(self) -> None:
        colour = ["$null", {"NSRGB": b"0 1 0"}]
        source = {"name": "a", "BackgroundColor": archive(colour, plistlib.FMT_BINARY), "Font": b"raw", "columnCount": 80}
        same = {"name": "a 1", "BackgroundColor": archive(colour, plistlib.FMT_XML), "Font": b"raw", "columnCount": 80,
                probe.KEY_MAP: {"$000D": "\x1b\r"}}
        self.assertEqual(probe.stored_differences(source, same), [])
        other = dict(same, BackgroundColor=archive(["$null", {"NSRGB": b"1 0 0"}], plistlib.FMT_XML), rowCount=24)
        self.assertEqual(probe.stored_differences(source, other), ["BackgroundColor", "rowCount"])
        self.assertTrue(probe.is_look_key("BackgroundColor"))
        self.assertTrue(probe.is_look_key("Font"))
        self.assertFalse(probe.is_look_key("rowCount"))

    def test_preference_differences_name_what_changed(self) -> None:
        before = {"Default Window Settings": "Basic", "Startup Window Settings": "Basic", "NSWindow Frame": "1",
                  "Window Settings": {"Basic": {"name": "Basic"}, "Pro": {"name": "Pro"}}}
        self.assertTrue(probe.profiles_restored(probe.preference_differences(before, dict(before, **{"NSWindow Frame": "2"}))))
        colour = ["$null", {"NSRGB": b"0 1 0"}]
        rewritten = probe.preference_differences({"Window Settings": {"Pro": {"TextColor": archive(colour, plistlib.FMT_BINARY)}}},
                                                 {"Window Settings": {"Pro": {"TextColor": archive(colour, plistlib.FMT_XML)}}})
        self.assertEqual(rewritten["changed_profiles"], [])
        after = {"Default Window Settings": "Basic 1", "Startup Window Settings": "Basic",
                 "Window Settings": {"Basic": {"name": "Basic", "x": 1}, "Basic 1": {}}}
        differences = probe.preference_differences(before, after)
        self.assertEqual(differences, {"added_profiles": ["Basic 1"], "removed_profiles": ["Pro"], "changed_profiles": ["Basic"],
                                       "changed_selection": ["Default Window Settings"], "other_keys": ["NSWindow Frame"]})
        self.assertFalse(probe.profiles_restored(differences))

    def test_only_recorded_names_the_prefix_and_their_numbered_copies_are_this_runs(self) -> None:
        imports = ["Homebrew", "a.b (c)"]
        for name in ("Homebrew", "Homebrew 1", "Homebrew 12", "Homebrew 1 2", "a.b (c)", "a.b (c) 3",
                     "metacodes-key-probe-1f2e3d", "metacodes-key-probe-1f2e3d 1"):
            self.assertTrue(probe.from_this_run(name, imports), name)
        for name in ("Mine", "Homebrew copy", "Homebrew 1a", "Homebrew  1", "Homebrew1", "Homebrew 1 ", "My Homebrew 1",
                     "aXb (c)", "Pro", "metacodes", ""):
            self.assertFalse(probe.from_this_run(name, imports), name)
        self.assertFalse(probe.from_this_run("Homebrew 1", []))

    def test_added_names_count_a_second_profile_of_the_same_name(self) -> None:
        self.assertEqual(probe.added_names(["Basic", "Pro"], ["Basic", "Pro", "Basic 1"]), ["Basic 1"])
        self.assertEqual(probe.added_names(["Basic"], ["Basic", "Basic"]), ["Basic"])
        self.assertEqual(probe.added_names(["Basic", "Pro"], ["Basic"]), [])


class ScriptTextTest(unittest.TestCase):
    def test_text_is_quoted_and_stays_ascii(self) -> None:
        self.assertEqual(probe.applescript_text('a "b" \\ c'), '"a \\"b\\" \\\\ c"')
        self.assertEqual(probe.applescript_text("中 1"), "(character id {20013, 32, 49} as text)")
        self.assertEqual(probe.applescript_text("a\tb"), "(character id {97, 9, 98} as text)")
        for source in (probe.inventory_script(), probe.profile_look_script("中文"), probe.tab_look_script("/dev/ttys001"),
                       probe.new_window_script("exec 'x'", "中文"), probe.selection_script("a", "b"), probe.delete_script("a"),
                       probe.dialogs_script(), probe.close_script("/dev/ttys002", ["/dev/ttys002"]), probe.QUIT_SCRIPT):
            source.encode("ascii")

    def test_no_variable_takes_a_word_the_applications_define(self) -> None:
        taken = {"front", "back", "middle", "title", "name", "contents", "tab", "window", "index", "id", "selected", "history"}
        sources = (probe.inventory_script(), probe.profile_look_script("a"), probe.tab_look_script("/dev/ttys001"),
                   probe.new_window_script("x", "a"), probe.selection_script("a", "b"), probe.delete_script("a"),
                   probe.dialogs_script(), probe.close_script("/dev/ttys002", ["/dev/ttys002"]), probe.QUIT_SCRIPT,
                   probe.key_script(probe.KEYS["return"], 1))
        for source in sources:
            for line in source.splitlines():
                words = line.split()
                if words[:1] == ["set"] and words[2:3] == ["to"]:
                    self.assertNotIn(words[1], taken, line)
                if words[:2] == ["repeat", "with"]:
                    self.assertNotIn(words[2], taken, line)

    def test_a_key_is_pressed_with_its_modifiers(self) -> None:
        self.assertIn("\tkey code 36 using {shift down}\n", probe.key_script(probe.KEYS["shift-return"], 1))
        self.assertIn("\tkey code 36\n", probe.key_script(probe.KEYS["return"], 1))
        self.assertIn("\tkey code 123 using {option down}\n", probe.key_script(probe.KEYS["option-left"], 1))
        guarded = probe.key_script(probe.KEYS["return"], 4).splitlines()
        self.assertIn('\t\t\tperform action "AXRaise" of (first window whose name contains "metacodes key probe [4]")', guarded)
        self.assertLess(guarded.index('\tif frontName is not "Terminal" then error "refused: the frontmost application is " & frontName & ", not Terminal"'),
                        guarded.index("\tkey code 36"))
        check = [line for line in guarded if line.startswith('\tif shown does not contain "metacodes key probe [4]" then error "refused')]
        self.assertEqual(len(check), 1)
        self.assertLess(guarded.index(check[0]), guarded.index("\tkey code 36"))

    def test_a_tab_is_addressed_by_its_tty(self) -> None:
        source = probe.tab_script("/dev/ttys004", 'set current settings of target to settings set "Basic 1"')
        self.assertIn('if (tty of tab i of w) is "/dev/ttys004" then', source)
        self.assertIn('\tset current settings of target to settings set "Basic 1"\nend tell\n', source)

    def test_only_the_guarded_key_script_presses_keys(self) -> None:
        self.assertFalse(hasattr(probe, "QUIT_KEY_SCRIPT"))
        self.assertEqual(probe.QUIT_SCRIPT, 'tell application "Terminal" to quit\n')
        sources = [probe.inventory_script(), probe.profile_look_script("a"), probe.tab_look_script("/dev/ttys001"),
                   probe.new_window_script("x", "a"), probe.selection_script("a", "b"), probe.delete_script("a"),
                   probe.dialogs_script(), probe.close_script("/dev/ttys002", ["/dev/ttys002"]), probe.QUIT_SCRIPT]
        for source in sources:
            self.assertNotIn("keystroke", source)
            self.assertNotIn("key code", source)
        pressed = probe.key_script(probe.KEYS["return"], 1)
        self.assertNotIn("keystroke", pressed)
        self.assertEqual(pressed.count("key code"), 1)

    def test_a_window_is_closed_only_when_every_tab_in_it_is_the_probes(self) -> None:
        lines = probe.close_script("/dev/ttys004", ["/dev/ttys004", "/dev/ttys007"]).splitlines()
        self.assertIn('\tset mine to {"/dev/ttys004", "/dev/ttys007"}', lines)
        check = lines.index('\t\tif mine does not contain there then return "shared"')
        self.assertLess(lines.index("\trepeat with i from 1 to (count of tabs of window id wid)"), check)
        self.assertLess(check, lines.index("\tclose window id wid"))
        self.assertEqual([line for line in lines if "close" in line], ["\tclose window id wid", '\treturn "closed"'])

    def test_answers_are_parsed(self) -> None:
        found = probe.parse_inventory("default\tBasic\nstartup\tPro\nprofile\tBasic\nprofile\tPro\nprofile\tBasic\n"
                                      "tab\t12\t/dev/ttys001\tBasic\ntab\t14\t/dev/ttys002\tPro\nnoise\n")
        self.assertEqual((found.default, found.startup, found.profiles), ("Basic", "Pro", ["Basic", "Pro", "Basic"]))
        self.assertEqual(found.tabs, {"/dev/ttys001": "Basic", "/dev/ttys002": "Pro"})
        self.assertEqual(found.windows, {"/dev/ttys001": "12", "/dev/ttys002": "14"})
        self.assertFalse(found.shares_window("/dev/ttys001", ["/dev/ttys001"]))
        merged = probe.parse_inventory("tab\t12\t/dev/ttys001\tBasic\ntab\t12\t/dev/ttys002\tPro\n")
        self.assertTrue(merged.shares_window("/dev/ttys001", ["/dev/ttys001"]))
        self.assertFalse(merged.shares_window("/dev/ttys001", ["/dev/ttys001", "/dev/ttys002"]))
        self.assertEqual(probe.parse_look("background color\t0,0,0\nfont name\tSF Mono\nnoise"),
                         {"background color": "0,0,0", "font name": "SF Mono"})
        self.assertEqual(probe.parse_dialogs("Terminal\tAXStandardWindow\t0\tProbe Window\nTerminal\tAXStandardWindow\t1\tProbe Window\n"
                                             "Terminal\tAXDialog\t0\tImport\nUserNotificationCenter\tAXSystemDialog\t0\t\n"),
                         ["Terminal: Probe Window (sheet)", "Terminal: Import", "UserNotificationCenter: AXSystemDialog"])


def fake_osascript(directory: Path, body: str) -> str:
    path = directory / "osascript"
    path.write_text("#!/bin/sh\n" + body, encoding="utf-8")
    path.chmod(0o755)
    return str(path)


@unittest.skipUnless(POSIX, "a pty and a shell script")
class RecorderTest(unittest.TestCase):
    def start(self, session: Path) -> tuple:
        import pty

        master, slave = pty.openpty()
        child = subprocess.Popen([sys.executable, str(SCRIPT), "record", "--session", str(session), "--max-seconds", "30"],
                                 stdin=slave, stdout=slave, stderr=subprocess.PIPE, close_fds=True)
        os.close(slave)
        shown: List[bytes] = []

        def drain() -> None:
            while True:
                try:
                    data = os.read(master, 1024)
                except OSError:
                    return
                if not data:
                    return
                shown.append(data)

        reader = threading.Thread(target=drain, daemon=True)
        reader.start()
        self.addCleanup(os.close, master)
        self.addCleanup(child.stderr.close)
        self.addCleanup(child.wait)
        self.addCleanup(child.kill)
        return master, child, shown

    def test_the_bytes_a_tty_receives_are_recorded_until_it_is_stopped(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            session = probe.Session(Path(directory), probe.Tools(), None)
            master, child, shown = self.start(session.directory)
            slot = session.new_slot(timeout=20)
            self.assertEqual(slot.number, 1)
            self.assertTrue(slot.tty.startswith("/dev/"))
            os.write(master, b"\x1b\r")
            deadline = time.time() + 10
            while time.time() < deadline and not slot.since(0):
                time.sleep(0.02)
            self.assertEqual(slot.since(0), "1b0d")
            mark = len(slot.lines())
            os.write(master, b"\r")
            while time.time() < deadline and not slot.since(mark):
                time.sleep(0.02)
            self.assertEqual(slot.since(mark), "0d")
            session.stop_recorders(timeout=10)
            self.assertEqual(child.wait(timeout=10), 0)
            self.assertTrue((slot.path / "done.json").exists())
            self.assertIn(b"\x1b]2;metacodes key probe [1]\x07metacodes key probe [1] on %s" % slot.tty.encode(), b"".join(shown))

    def test_two_recorders_take_two_slots_and_ctrl_d_ends_one(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            session = probe.Session(Path(directory), probe.Tools(), None)
            first_master, first, _ = self.start(session.directory)
            one = session.new_slot(timeout=20)
            _, second, _ = self.start(session.directory)
            two = session.new_slot(timeout=20)
            self.assertEqual((one.number, two.number), (1, 2))
            self.assertNotEqual(one.tty, two.tty)
            os.write(first_master, b"\x04")
            self.assertEqual(first.wait(timeout=10), 0)
            self.assertIsNone(second.poll())
            self.assertEqual(one.since(0), "")
            session.stop_recorders(timeout=10)
            self.assertEqual(second.wait(timeout=10), 0)

    def test_a_slot_stops_on_its_own_stop_file_and_the_others_keep_recording(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            session = probe.Session(Path(directory), probe.Tools(), None)
            _, first, _ = self.start(session.directory)
            one = session.new_slot(timeout=20)
            _, second, _ = self.start(session.directory)
            two = session.new_slot(timeout=20)
            (one.path / "stop").touch()
            self.assertEqual(first.wait(timeout=10), 0)
            self.assertTrue((one.path / "done.json").exists())
            self.assertIsNone(second.poll())
            session.stop_recorders(timeout=10)
            self.assertEqual(second.wait(timeout=10), 0)
            self.assertEqual(two.number, 2)


class PressInto:
    name = "fake"
    wait = 0.5

    def __init__(self, plan: List[tuple]) -> None:
        self.plan = plan
        self.pressed: List[str] = []

    def press(self, key: probe.Key, slot: probe.Slot) -> str:
        self.pressed.append(key.label)
        target, data = self.plan.pop(0)
        if target is not None:
            with (target / "keys.jsonl").open("a", encoding="utf-8") as out:
                out.write(json.dumps({"at": 0, "hex": data}) + "\n")
        return ""


class MeasureTest(unittest.TestCase):
    def slots(self, session: probe.Session, count: int) -> List[probe.Slot]:
        made = []
        for number in range(1, count + 1):
            path = session.directory / ("slot-%d" % number)
            path.mkdir()
            probe.write_json(path / "ready.json", {"slot": number, "tty": "/dev/ttys00%d" % number, "pid": 1})
            made.append(session.new_slot(timeout=1))
        return made

    def test_a_key_is_read_from_the_window_it_was_pressed_in(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            keys = PressInto([(root / "slot-1", "1b0d"), (root / "slot-1", "0d")])
            session = probe.Session(root, probe.Tools(), keys)
            one, _ = self.slots(session, 2)
            focused: List[int] = []
            first = session.measure(one, "shift-return", lambda slot: focused.append(slot.number))
            self.assertEqual((first.hex, first.elsewhere, focused), ("1b0d", {}, [1]))
            self.assertEqual(session.measure(one, "return").hex, "0d")
            self.assertEqual(keys.pressed, ["Shift+Return", "Return"])

    def test_a_key_that_went_to_another_window_is_pressed_again_and_reported(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            keys = PressInto([(root / "slot-2", "0d"), (root / "slot-1", "1b0d")])
            session = probe.Session(root, probe.Tools(), keys)
            one, _ = self.slots(session, 2)
            seen = session.measure(one, "shift-return")
            self.assertEqual((seen.hex, seen.elsewhere), ("1b0d", {"slot-2": "0d"}))

    def test_a_key_that_sends_nothing_is_pressed_once(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            keys = PressInto([(None, "")])
            session = probe.Session(Path(directory), probe.Tools(), keys)
            (one,) = self.slots(session, 1)
            self.assertEqual(session.measure(one, "shift-return").hex, "")
            self.assertEqual(keys.pressed, ["Shift+Return"])


@unittest.skipUnless(POSIX, "a shell script stands in for osascript")
class ScriptsTest(unittest.TestCase):
    def test_a_script_runs_inside_the_agent_and_its_answer_comes_back(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            session = root / "session"
            session.mkdir()
            osascript = fake_osascript(root, 'grep -q inventory "$1" && { echo "default\tBasic"; exit 0; }\necho "refused (-1743)" >&2\nexit 1\n')
            agent = threading.Thread(target=probe.serve, args=(session, osascript, 30.0))
            agent.start()
            try:
                scripts = probe.Scripts(session, probe.Tools(osascript="/nonexistent/osascript"), ["agent", "harness"])
                answer = scripts.ask("inventory", "inventory\n")
                self.assertEqual((answer.ok, answer.out, answer.origin), (True, "default\tBasic", "agent"))
                self.assertEqual(scripts.chosen, "agent")
                refused = scripts.ask("delete", "delete\n")
                self.assertEqual((refused.ok, refused.err, refused.origin), (False, "refused (-1743)", "agent"))
                with self.assertRaisesRegex(probe.ProbeError, "refused"):
                    refused.text()
                self.assertEqual([attempt["origin"] for attempt in scripts.attempts], ["agent"])
            finally:
                (session / "stop").touch()
                agent.join(timeout=10)
            self.assertFalse(agent.is_alive())

    def test_the_calling_process_is_tried_when_the_agent_does_not_answer(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            osascript = fake_osascript(root, "echo ok\n")
            with mock.patch.object(probe, "time", Clock()):
                scripts = probe.Scripts(root / "session", probe.Tools(osascript=osascript), ["agent", "harness"])
                started = time.monotonic()
                answer = scripts.ask("inventory", "x\n")
                elapsed = time.monotonic() - started
            if elapsed > SLOW_FAKE_OSASCRIPT_S:
                sys.stderr.write("the harness's fake osascript took %.2f s to exit (over %.0f s)\n" % (elapsed, SLOW_FAKE_OSASCRIPT_S))
            self.assertEqual((answer.ok, answer.origin, scripts.chosen, scripts.origins), (True, "harness", "harness", ["harness"]))
            self.assertEqual([(attempt["origin"], attempt["ok"], attempt["timed_out"]) for attempt in scripts.attempts],
                             [("agent", False, True), ("harness", True, False)])

    def test_an_abort_stops_waiting_for_an_agent_that_does_not_answer(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            osascript = fake_osascript(root, "echo ok\n")
            clock = Clock()
            with mock.patch.object(probe, "time", clock):
                waiting = probe.Scripts(root / "waiting", probe.Tools(osascript=osascript), ["agent", "harness"])
                started = clock.now
                self.assertEqual(waiting.ask("inventory", "x\n").origin, "harness")
                self.assertGreater(clock.now - started, 39.0)
                scripts = probe.Scripts(root / "session", probe.Tools(osascript=osascript), ["agent", "harness"])
                scripts.abort()
                started = clock.now
                first = scripts.ask("inventory", "x\n")
                second = scripts.ask("inventory", "x\n")
                self.assertEqual((first.ok, first.origin, second.origin), (True, "harness", "harness"))
                self.assertLess(clock.now - started, probe.ABORTED_WAIT + 1)
                self.assertEqual(scripts.origins, ["harness"])

    def test_an_abort_gives_up_an_agent_that_was_chosen_before_it_stopped_answering(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            clock = Clock()
            with mock.patch.object(probe, "time", clock):
                scripts = probe.Scripts(root / "session", probe.Tools(osascript=fake_osascript(root, "echo ok\n")),
                                        ["agent", "harness"])
                scripts.chosen = "agent"
                scripts.abort()
                started = clock.now
                answer = scripts.ask("inventory", "x\n")
                self.assertEqual((answer.ok, answer.origin, scripts.chosen, scripts.origins), (True, "harness", "harness", ["harness"]))
                self.assertLess(clock.now - started, probe.ABORTED_WAIT + 1)

    def test_a_script_that_never_answers_is_given_up(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            scripts = probe.Scripts(root / "session", probe.Tools(osascript=fake_osascript(root, "exec sleep 30\n")), ["harness"],
                                    first_timeout=0.3, timeout=0.3)
            answer = scripts.ask("inventory", "x\n")
            self.assertEqual((answer.ok, answer.timed_out, scripts.origins), (False, True, []))
            again = scripts.ask("inventory", "x\n")
            self.assertEqual((again.ok, again.origin), (False, "none"))
            self.assertEqual(len(scripts.attempts), 1)


class Clock:
    def __init__(self) -> None:
        self.now = 1000.0

    def time(self) -> float:
        return self.now

    def sleep(self, seconds: float) -> None:
        self.now += seconds


class Killed(BaseException):
    pass


class FakeTerminal:
    name = "fake"
    wait = 1.0
    terminal = Path("/nonexistent/Terminal.app")
    python = "python3"
    screencapture = "screencapture"
    user_tty = "/dev/ttys900"

    def __init__(self, session: Path, automation: bool = True, writes_back: bool = False, tabbing: bool = False,
                 startup_key: bool = True) -> None:
        self.session = session
        self.automation = automation
        self.writes_back = writes_back
        self.tabbing = tabbing
        self.startup_saved = startup_key
        self.presses = 0
        self.replaced = 0
        self.refuse_from: Optional[int] = None
        self.locked = False
        self.running = True
        self.quits = False
        self.quit_requests: List[str] = []
        self.stop_at_import: Optional[int] = None
        self.user_adds_at_import: Optional[int] = None
        self.user_startup_at_select: Optional[int] = None
        self.select_fails_from: Optional[int] = None
        self.selects = 0
        self.stop_with: BaseException = probe.Interrupted("stopped by SIGTERM")
        self.live: Dict[str, Dict[str, Any]] = {
            "Basic": {"name": "Basic", "look": "plain"}, "Pro": {"name": "Pro", "look": "dark"}}
        self.default = "Basic"
        self.startup = "Basic"
        self.saved: Dict[str, Any] = {}
        self.tabs: Dict[str, str] = {}
        self.windows: Dict[str, str] = {}
        self.opened = 0
        self.close_calls: List[str] = []
        self.typed: Dict[str, List[str]] = {}
        self.recorders: Dict[str, Path] = {}
        self.focused: Optional[str] = None
        self.attempts: List[Dict[str, Any]] = []
        self.origins = ["agent", "harness"]
        self.imports: List[str] = []
        self.aborted = False
        if tabbing:
            self.tabs[self.user_tty] = "Basic"
            self.windows[self.user_tty] = "users"
        self.save()

    def abort(self) -> None:
        self.aborted = True

    def save(self) -> None:
        self.saved = {"Default Window Settings": self.default, "Window Settings": json.loads(json.dumps(self.live))}
        if self.startup_saved:
            self.saved["Startup Window Settings"] = self.startup

    def answer(self, out: str = "ok") -> probe.Answer:
        if not self.automation:
            return probe.Answer(False, "", "Not authorized to send Apple events to Terminal. (-1743)", 0.1, False, "agent")
        return probe.Answer(True, out, "", 0.1, False, "agent")

    def require(self) -> None:
        self.answer().text()

    def tab(self, profile: str, recorder: bool) -> str:
        self.opened += 1
        tty = "/dev/ttys%03d" % self.opened
        self.tabs[tty] = profile
        self.windows[tty] = "users" if self.tabbing else "window-%d" % self.opened
        self.focused = tty
        if recorder:
            self.record(tty)
        return tty

    def record(self, tty: str) -> None:
        number, slot = probe.claim_slot(self.session)
        (slot / "keys.jsonl").touch()
        probe.write_json(slot / "ready.json", {"slot": number, "tty": tty, "pid": 1})
        self.recorders[tty] = slot

    def open_in_terminal(self, path: Optional[Path]) -> None:
        self.running = True
        if path is None:
            return
        if path.name == "agent.command":
            probe.write_json(self.session / "agent.json", {"tty": self.tab(self.default, False), "pid": 1})
        elif path.suffix == ".command":
            self.tab(self.default, True)
        else:
            profile = plistlib.loads(path.read_bytes())
            name = profile["name"]
            while name in self.live:
                name += " 1"
            self.live[name] = dict(profile, name=name)
            self.imports.append(name)
            if self.user_adds_at_import == len(self.imports):
                self.live["Mine"] = {"name": "Mine", "look": "own"}
            self.save()
            self.tab(name, False)
            if self.stop_at_import == len(self.imports):
                raise self.stop_with

    def quit_terminal(self, path: Path) -> Dict[str, Any]:
        self.quit_requests.append(path.read_text(encoding="ascii"))
        if self.quits:
            self.running = False
        return {"ok": True, "out": "", "err": "", "seconds": 0.1, "timed_out": False}

    def as_xml(self, path: Path) -> bool:
        return False

    def screen_locked(self) -> bool:
        return self.locked

    def builtin_map(self) -> Dict[str, str]:
        return dict(BUILTIN)

    def system(self) -> Dict[str, str]:
        return {"macos": "27.3", "build": "x", "machine": "arm64", "terminal": "2.15 (489)"}

    def terminal_running(self) -> bool:
        return self.running

    def export(self, path: Path) -> Dict[str, Any]:
        return json.loads(json.dumps(self.saved))

    def replace(self, settings: Dict[str, Any], path: Path) -> None:
        self.replaced += 1
        self.saved = json.loads(json.dumps(settings))

    def inventory(self) -> probe.Inventory:
        self.require()
        return probe.Inventory(self.default, self.startup, list(self.live), dict(self.tabs), dict(self.windows))

    def new_window(self, command: str, profile: Optional[str]) -> str:
        self.require()
        return self.tab(profile or self.default, "record" in command)

    def run_in_tab(self, tty: str, command: str) -> probe.Answer:
        if self.automation:
            self.typed.setdefault(tty, []).append(command)
            if "record" in command:
                self.record(tty)
        return self.answer()

    def switch(self, tty: str, profile: str) -> probe.Answer:
        if self.automation:
            self.tabs[tty] = profile
        return self.answer(profile)

    def select(self, default: str, startup: str) -> probe.Answer:
        self.selects += 1
        if self.select_fails_from is not None and self.selects >= self.select_fails_from:
            return probe.Answer(False, "", "Terminal got an error: can't set default settings (-10006)", 0.1, False, "agent")
        if self.automation:
            self.default, self.startup = default, startup
            self.startup_saved = True
            self.save_selection()
            if self.user_startup_at_select == self.selects:
                self.startup = "Pro"
                self.saved["Startup Window Settings"] = "Pro"
        return self.answer(default + "\t" + startup)

    def save_selection(self) -> None:
        if self.writes_back:
            self.save()
        self.saved["Default Window Settings"] = self.default
        self.saved["Startup Window Settings"] = self.startup

    def delete(self, profile: str) -> probe.Answer:
        if self.automation:
            del self.live[profile]
            self.saved["Window Settings"].pop(profile, None)
        return self.answer()

    def profile_look(self, profile: str) -> Dict[str, str]:
        self.require()
        return {"font name": self.live[profile]["look"]}

    def tab_look(self, tty: str) -> Dict[str, str]:
        self.require()
        return {"font name": self.live[self.tabs[tty]]["look"]}

    def focus(self, tty: str, title: str) -> probe.Answer:
        if self.automation:
            self.focused = tty
        return self.answer()

    def close(self, tty: str, owned: Sequence[str]) -> probe.Answer:
        if not self.automation:
            return self.answer()
        self.close_calls.append(tty)
        together = [other for other, window in self.windows.items() if window == self.windows[tty]]
        if any(other not in owned for other in together):
            return self.answer("shared")
        for other in together:
            del self.tabs[other]
            del self.windows[other]
        return self.answer("closed")

    def press(self, key: probe.Key, slot: probe.Slot) -> str:
        self.presses += 1
        if self.refuse_from is not None and self.presses >= self.refuse_from:
            return "refused: the frontmost application is Safari, not Terminal"
        assert self.focused is not None
        mapped = probe.maps_shift_return(self.live[self.tabs[self.focused]])
        data = "1b0d" if key.label == "Shift+Return" and mapped else "0d"
        with (self.recorders[self.focused] / "keys.jsonl").open("a", encoding="utf-8") as out:
            out.write(json.dumps({"at": 0, "hex": data}) + "\n")
        return ""

    def dialogs(self) -> Optional[List[str]]:
        return []


class ReloadExperimentTest(unittest.TestCase):
    def experiment(self, out: Path, world: FakeTerminal, base: str, set_default: bool = True,
                   restart: bool = False) -> probe.ReloadExperiment:
        session = probe.Session(out / "session", world, world)
        options = probe.Options(out=out, base=base, set_default=set_default, restart_terminal=restart)
        return probe.ReloadExperiment(options, world, session, world, world, world, log=io.StringIO())

    def run_in(self, directory: str, base: str, automation: bool = True, set_default: bool = True,
               outside_edit: bool = False, refuse_from: Optional[int] = None, locked: bool = False,
               restart: bool = False, prepare: Optional[Callable[[FakeTerminal], None]] = None, **world_options: Any) -> tuple:
        out = Path(directory) / "out"
        world = FakeTerminal(out / "session", automation, writes_back=outside_edit, **world_options)
        world.refuse_from = refuse_from
        world.locked = locked
        if outside_edit:
            world.saved["Window Settings"]["Pro"]["keyMapBoundKeys"] = {"$000D": "\x1b\r"}
        if prepare is not None:
            prepare(world)
        with mock.patch.object(probe, "time", Clock()):
            results = self.experiment(out, world, base, set_default, restart).run()
        return world, results, out

    def test_a_temporary_profile_goes_through_the_three_routes_and_leaves_nothing(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            world, results, out = self.run_in(directory, "temp")
            base = results["base"]["profile"]
            self.assertTrue(base.startswith("metacodes-key-probe-"))
            self.assertEqual(world.imports, [base, base + " 1"])
            self.assertEqual(results["base"], {"profile": base, "source": "Basic", "mode": "temp", "in_preferences": True,
                                               "stored_differences": [], "visible_differences": []})
            self.assertEqual(results["baseline"], {"shift_return": "0d", "return": "0d"})
            routes = results["routes"]
            self.assertEqual((routes["import"]["current_tab"], routes["import"]["new_window"], routes["import"]["imported_name"]),
                             ("0d", "1b0d", base + " 1"))
            self.assertEqual((routes["import"]["visible_differences"], routes["import"]["stored_differences"]), ([], []))
            self.assertEqual((routes["switch"]["current_tab"], routes["switch"]["new_window"], routes["switch"]["new_window_profile"]),
                             ("1b0d", "1b0d", base + " 1"))
            self.assertEqual(routes["switch"]["other_keys"], {"return": "0d", "f5": "0d", "shift-right": "0d", "option-left": "0d"})
            self.assertTrue(routes["switch"]["selection_restored"])
            self.assertEqual((routes["reimport"]["before"], routes["reimport"]["after_defaults_import"],
                              routes["reimport"]["current_tab"], routes["reimport"]["new_window"]), ("0d", "0d", "0d", "0d"))
            self.assertTrue(routes["reimport"]["mapping_in_preferences"])
            self.assertEqual(results["undo"]["delete"], {base: "deleted", base + " 1": "deleted"})
            self.assertEqual((results["undo"]["mapping_lost"], results["undo"]["mapping_missing"]), ([], []))
            self.assertEqual((set(results["undo"]["windows"].values()), len(results["undo"]["windows"])), ({"closed"}, 6))
            self.assertEqual(results["undo"]["helper_window"], "closes itself")
            self.assertEqual(list(world.typed.values()).count(["exit"]), 1)
            self.assertTrue(results["undo"]["profiles_restored"])
            self.assertFalse(world.aborted)
            self.assertEqual((sorted(world.live), world.default, world.startup), (["Basic", "Pro"], "Basic", "Basic"))
            self.assertEqual(sorted(world.saved["Window Settings"]), ["Basic", "Pro"])
            self.assertEqual(world.saved["Window Settings"]["Basic"], {"name": "Basic", "look": "plain"})
            self.assertEqual(set(world.tabs.values()), {"Basic"})
            self.assertEqual(json.loads((out / "results.json").read_text(encoding="utf-8"))["routes"], routes)
            table = (out / "results.md").read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(table), 5)
            self.assertIn("| 27.3 (arm64) | 1. `open` an exported profile with the mapping | `0d` | `1b 0d` | none | kept | `%s 1` |" % base, table[2])
            self.assertIn("`delete settings set` removed it; saved profiles as before", table[2])
            self.assertIn("| `1b 0d` | `1b 0d` |", table[3])
            self.assertIn("default and startup set back", table[3])
            self.assertIn("| `0d` | `0d` |", table[4])

    def test_the_default_profile_can_be_the_one_under_test_and_is_put_back(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            world, results, _ = self.run_in(directory, "default")
            self.assertEqual(results["base"], {"profile": "Basic", "source": "Basic", "mode": "default"})
            self.assertEqual(world.imports, ["Basic 1"])
            self.assertEqual(results["routes"]["import"]["imported_name"], "Basic 1")
            self.assertEqual(results["routes"]["switch"]["current_tab"], "1b0d")
            self.assertEqual(results["routes"]["reimport"]["current_tab"], "0d")
            self.assertTrue(results["undo"]["edited_preferences"])
            self.assertTrue(results["undo"]["profiles_restored"])
            self.assertEqual(world.saved["Window Settings"], {"Basic": {"name": "Basic", "look": "plain"}, "Pro": {"name": "Pro", "look": "dark"}})

    def test_without_set_default_the_default_profile_is_never_selected(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            world, results, _ = self.run_in(directory, "temp", set_default=False)
            switch = results["routes"]["switch"]
            self.assertEqual((switch["current_tab"], switch["new_window"]), ("1b0d", None))
            self.assertIn("--set-default", switch["new_window_note"])
            self.assertNotIn("selected", switch)
            self.assertIn("not run: making it the default profile needs --set-default", probe.render_table([results]))

    def test_a_profile_terminal_wrote_back_over_an_outside_edit_is_put_back(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            world, results, _ = self.run_in(directory, "temp", outside_edit=True)
            self.assertEqual(results["undo"]["before_edit"]["changed_profiles"], ["Pro"])
            self.assertEqual((results["undo"]["mapping_lost"], results["undo"]["mapping_missing"]), (["Pro"], []))
            self.assertTrue(results["undo"]["edited_preferences"])
            self.assertTrue(results["undo"]["profiles_restored"])
            self.assertEqual(world.saved["Window Settings"]["Pro"],
                             {"name": "Pro", "look": "dark", "keyMapBoundKeys": {"$000D": "\x1b\r"}})
            self.assertEqual(sorted(world.saved["Window Settings"]), ["Basic", "Pro"])
            rows = probe.render_table([results]).splitlines()
            self.assertIn("Terminal had rewritten `Pro`, put back with `defaults import`; "
                          "the Shift+Return mapping was missing from `Pro` after the delete; saved profiles as before", rows[2])
            self.assertIn("the mapping went with the temporary profile; Terminal had rewritten `Pro`", rows[4])

    def test_a_refused_key_ends_the_run_and_everything_is_put_back(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            world, results, _ = self.run_in(directory, "temp", refuse_from=4)
            base = results["base"]["profile"]
            self.assertEqual(world.presses, 4)
            routes = results["routes"]
            self.assertEqual(sorted(routes), ["import"])
            self.assertEqual((routes["import"]["new_window"], "current_tab" in routes["import"]), ("1b0d", False))
            self.assertIn("Shift+Return was not pressed: refused: the frontmost application is Safari", routes["import"]["error"])
            self.assertEqual(results["error"], routes["import"]["error"])
            self.assertEqual(results["undo"]["delete"], {base: "deleted", base + " 1": "deleted"})
            self.assertTrue(results["undo"]["profiles_restored"])
            self.assertTrue(world.aborted)
            self.assertEqual((sorted(world.live), world.default), (["Basic", "Pro"], "Basic"))
            rows = probe.render_table([results]).splitlines()
            self.assertIn("| not run: Shift+Return was not pressed: refused: the frontmost application is Safari, not Terminal | `1b 0d` |", rows[2])
            self.assertIn("| not run: Shift+Return was not pressed", rows[3])

    def test_a_refused_first_key_stops_before_anything_is_imported_twice(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            world, results, _ = self.run_in(directory, "temp", refuse_from=1)
            self.assertEqual((world.presses, results["routes"], len(world.imports)), (1, {}, 1))
            self.assertIn("refused", results["error"])
            self.assertTrue(results["undo"]["profiles_restored"])
            self.assertEqual(sorted(world.live), ["Basic", "Pro"])

    def test_a_locked_screen_stops_the_run_before_terminal_is_touched(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            world, results, _ = self.run_in(directory, "temp", locked=True)
            self.assertIn("the screen is locked", results["error"])
            self.assertEqual((world.presses, world.imports, world.tabs, world.replaced), (0, [], {}, 0))
            self.assertEqual(results["undo"], {"nothing_started": True, "helper_window": "no helper window"})

    def test_a_terminal_that_will_not_quit_is_reported_and_gets_no_key(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            plain, _, _ = self.run_in(directory + "/plain", "temp")
            world, results, out = self.run_in(directory + "/restart", "temp", restart=True)
            self.assertEqual(results["undo"]["after_restart"],
                             {"quit": False, "note": "Terminal did not quit when asked; no key is sent to make it"})
            self.assertEqual(world.quit_requests, [probe.QUIT_SCRIPT])
            self.assertEqual((out / "session" / "close.applescript").read_text(encoding="ascii"), probe.QUIT_SCRIPT)
            self.assertEqual((world.presses, world.running), (plain.presses, True))
            for row in probe.render_table([results]).splitlines()[2:]:
                self.assertIn("Terminal did not quit, so it was not reopened", row)

    def test_a_terminal_that_quits_is_reopened_and_compared(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            world, results, _ = self.run_in(directory, "temp", restart=True, prepare=lambda made: setattr(made, "quits", True))
            check = results["undo"]["after_restart"]
            self.assertEqual((check["quit"], check["quit_again"], check["profiles_restored"]), (True, True, True))
            self.assertEqual(world.quit_requests, [probe.QUIT_SCRIPT, probe.QUIT_SCRIPT])
            self.assertIn("same after reopening Terminal", probe.render_table([results]).splitlines()[2])

    def test_probe_tabs_that_joined_the_users_window_are_left_open(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            world, results, out = self.run_in(directory, "temp", tabbing=True)
            self.assertEqual(results["routes"]["switch"]["current_tab"], "1b0d")
            self.assertEqual(world.tabs[world.user_tty], "Basic")
            self.assertEqual(world.close_calls, [])
            self.assertNotIn(world.user_tty, world.typed)
            self.assertEqual((set(results["undo"]["windows"].values()), len(results["undo"]["windows"])), ({probe.SHARED_WINDOW}, 6))
            self.assertEqual(results["undo"]["helper_window"], probe.SHARED_WINDOW)
            self.assertIn('if mine does not contain there then return "shared"',
                          (out / "session" / "close.applescript").read_text(encoding="ascii"))
            self.assertTrue(results["undo"]["profiles_restored"])
            self.assertIn("6 probe tab(s) left open in a window with other tabs", probe.render_table([results]).splitlines()[2])

    def test_a_startup_key_left_pointing_at_this_runs_profile_is_taken_out(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            world, results, out = self.run_in(directory, "temp", startup_key=False,
                                              prepare=lambda made: setattr(made, "select_fails_from", 2))
            imported = results["routes"]["import"]["imported_name"]
            self.assertFalse(results["routes"]["switch"]["selection_restored"])
            self.assertEqual(results["undo"]["before_edit"]["changed_selection"], ["Default Window Settings", "Startup Window Settings"])
            self.assertEqual(results["routes"]["switch"]["selection_in_preferences"], [imported, imported])
            self.assertEqual(world.saved["Default Window Settings"], "Basic")
            self.assertEqual(sorted(world.saved), ["Default Window Settings", "Window Settings"])
            self.assertEqual(results["undo"]["left_alone"]["selection"], {})
            self.assertTrue(results["undo"]["profiles_restored"])

    def test_a_startup_key_pointing_at_the_users_profile_is_left_and_listed(self) -> None:
        for at, value in ((None, "Basic"), (2, "Pro")):
            with self.subTest(value=value), tempfile.TemporaryDirectory() as directory:
                before: List[Dict[str, Any]] = []

                def prepare(made: FakeTerminal) -> None:
                    made.user_startup_at_select = at
                    before.append(made.export(Path("before")))

                world, results, out = self.run_in(directory, "temp", startup_key=False, prepare=prepare)
                self.assertNotIn("Startup Window Settings", before[0])
                self.assertEqual(world.saved["Startup Window Settings"], value)
                self.assertEqual(world.startup, value)
                self.assertEqual(results["undo"]["left_alone"]["selection"], {"Startup Window Settings": value})
                self.assertNotIn("edited_preferences", results["undo"])
                self.assertTrue(results["undo"]["profiles_restored"])
                self.assertIn("not from this run, left alone: Startup Window Settings = `%s`; this run's changes are undone" % value,
                              probe.render_table([results]).splitlines()[2])
                selects = world.selects
                again = self.experiment(out, world, "temp")
                with mock.patch.object(probe, "time", Clock()):
                    undone = probe.restore(again, probe.read_json(out / "state.json"), before[0])
                self.assertTrue(undone["profiles_restored"])
                self.assertEqual(undone["left_alone"]["selection"], {"Startup Window Settings": value})
                self.assertEqual((world.saved["Startup Window Settings"], world.startup, world.selects), (value, value, selects))

    def test_a_profile_the_user_made_during_the_run_is_left_and_listed(self) -> None:
        for base in ("temp", "default"):
            with self.subTest(base=base), tempfile.TemporaryDirectory() as directory:
                world, results, out = self.run_in(directory, base, prepare=lambda made: setattr(made, "user_adds_at_import", 1))
                imported = results["routes"]["import"]["imported_name"]
                self.assertEqual(results["routes"]["switch"]["current_tab"], "1b0d")
                self.assertEqual(results["undo"]["delete"][imported], "deleted")
                self.assertNotIn("Mine", results["undo"]["delete"])
                self.assertEqual((sorted(world.live), sorted(world.saved["Window Settings"])), (["Basic", "Mine", "Pro"],) * 2)
                self.assertEqual(world.saved["Window Settings"]["Mine"], {"name": "Mine", "look": "own"})
                alone = results["undo"]["left_alone"]
                self.assertEqual((alone["profiles_in_terminal"], alone["profiles_in_preferences"]), (["Mine"], ["Mine"]))
                self.assertEqual((results["undo"]["left_in_terminal"], results["undo"]["left_in_preferences"]), ([], []))
                self.assertTrue(results["undo"]["profiles_restored"])
                self.assertIn("not from this run, left alone: profile `Mine`; this run's changes are undone",
                              probe.render_table([results]).splitlines()[2])

    def test_a_run_stopped_while_importing_takes_the_import_out(self) -> None:
        for base, expected in (("default", ["Basic 1"]), ("temp", None)):
            with self.subTest(base=base), tempfile.TemporaryDirectory() as directory:
                world, results, out = self.run_in(directory, base, prepare=lambda made: setattr(made, "stop_at_import", 1))
                self.assertEqual(results["error"], "stopped by SIGTERM")
                self.assertEqual(list(results["undo"]["delete"].values()), ["deleted"])
                self.assertEqual(list(results["undo"]["delete"]), expected or world.imports)
                self.assertEqual((sorted(world.live), sorted(world.saved["Window Settings"])), (["Basic", "Pro"], ["Basic", "Pro"]))
                self.assertTrue(results["undo"]["profiles_restored"])
                self.assertEqual(set(world.tabs.values()), {"Basic"})
                self.assertEqual(set(results["undo"]["windows"].values()), {"closed"})
                self.assertTrue((out / "results.json").exists())

    def test_restore_after_a_killed_import_removes_what_the_backup_does_not_have(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            out = Path(directory) / "out"
            world = FakeTerminal(out / "session")
            world.stop_at_import = 1
            world.user_adds_at_import = 1
            world.stop_with = Killed()
            first = self.experiment(out, world, "default")
            with mock.patch.object(probe, "time", Clock()), mock.patch.object(first, "wind_up", lambda: None):
                with self.assertRaises(Killed):
                    first.run()
            self.assertEqual((sorted(world.live), sorted(world.saved["Window Settings"])), (["Basic", "Basic 1", "Mine", "Pro"],) * 2)
            state = probe.read_json(out / "state.json")
            self.assertEqual((state["importing"], state["imports"], state["initial_profiles"], state["created"]),
                             ("Basic", ["Basic"], ["Basic", "Pro"], []))
            tabs = dict(world.tabs)
            again = self.experiment(out, world, "default")
            with mock.patch.object(probe, "time", Clock()):
                undone = probe.restore(again, state, first.before)
            self.assertEqual(undone["delete"], {"Basic 1": "deleted"})
            self.assertEqual((undone["left_in_terminal"], undone["left_in_preferences"], undone["profiles_restored"]), ([], [], True))
            self.assertEqual((undone["left_alone"]["profiles_in_terminal"], undone["left_alone"]["profiles_in_preferences"]), (["Mine"], ["Mine"]))
            self.assertEqual((sorted(world.live), sorted(world.saved["Window Settings"])), (["Basic", "Mine", "Pro"],) * 2)
            self.assertEqual(world.saved["Window Settings"]["Basic"], {"name": "Basic", "look": "plain"})
            self.assertEqual(world.close_calls, [])
            self.assertEqual({tty: world.tabs.get(tty) for tty in tabs}, tabs)
            self.assertEqual(set(undone["windows"].values()), {"left open: restore closes no windows"})

    def test_a_profile_added_under_an_existing_name_is_not_deleted_by_name(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            out = Path(directory) / "out"
            world = FakeTerminal(out / "session")
            run = self.experiment(out, world, "temp")
            run.before = run.export("before")
            run.initial_profiles = ["Basic", "Pro"]
            run.imports = ["Basic"]
            deleted: List[str] = []
            listed = probe.Inventory("Basic", "Basic", ["Basic", "Pro", "Basic", "Basic 1", "Basic 1 2", "Basic copy", "Basically"], {}, {})
            with mock.patch.object(world, "inventory", lambda: listed), \
                    mock.patch.object(world, "delete", lambda name: deleted.append(name) or world.answer()):
                undo: Dict[str, Any] = {}
                run.delete_added(undo)
            self.assertEqual(deleted, ["Basic 1", "Basic 1 2"])
            self.assertEqual(undo["delete"], {"Basic": "not deleted: a profile that was there before has the same name",
                                              "Basic 1": "deleted", "Basic 1 2": "deleted"})
            self.assertEqual(undo["left_alone"]["profiles_in_terminal"], ["Basic copy", "Basically"])

    def test_no_focus_leaves_the_window_order_alone(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            out = Path(directory) / "out"
            world = FakeTerminal(out / "session")
            session = probe.Session(out / "session", world, world)
            slot = probe.Slot(1, out / "session" / "slot-1", "/dev/ttys009")
            for focus, expected in ((True, "/dev/ttys009"), (False, None)):
                world.focused = None
                run = probe.ReloadExperiment(probe.Options(out=out, focus=focus), world, session, world, world, world, log=io.StringIO())
                run.focus(slot)
                self.assertEqual(world.focused, expected)

    def test_a_terminal_that_refuses_applescript_is_reported_and_left_as_it_was(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            world, results, _ = self.run_in(directory, "temp", automation=False)
            self.assertIn("-1743", results["error"])
            self.assertEqual(results["routes"], {})
            self.assertTrue(results["undo"]["profiles_restored"])
            self.assertEqual((sorted(world.live), world.imports, world.replaced), (["Basic", "Pro"], [], 0))
            table = probe.render_table([results]).splitlines()
            self.assertEqual(len(table), 5)
            for row in table[2:]:
                self.assertIn("not run: Terminal did not run the AppleScript", row)


class Windows:
    def __init__(self, windows: Dict[str, str], says: str = "closed") -> None:
        self.windows = windows
        self.says = says
        self.closed: List[tuple] = []

    def inventory(self) -> probe.Inventory:
        return probe.Inventory(tabs={tty: "Basic" for tty in self.windows}, windows=dict(self.windows))

    def close(self, tty: str, owned: Sequence[str]) -> probe.Answer:
        self.closed.append((tty, sorted(owned)))
        return probe.Answer(True, self.says, "", 0.1, False, "agent")


class CloseOwnedTest(unittest.TestCase):
    def session(self, directory: str, slots: Sequence[str], agent: Optional[str] = None) -> probe.Session:
        session = probe.Session(Path(directory), probe.Tools(), None)
        session.slots = {at: probe.Slot(at, Path(directory) / ("slot-%d" % at), tty) for at, tty in enumerate(slots, 1)}
        if agent is not None:
            probe.write_json(Path(directory) / "agent.json", {"tty": agent, "pid": 1})
        return session

    def test_a_window_of_its_own_is_closed_and_a_shared_one_is_not(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            session = self.session(directory, ["/dev/a", "/dev/b", "/dev/c", "/dev/gone"])
            control = Windows({"/dev/a": "1", "/dev/b": "2", "/dev/user": "2", "/dev/c": "3"})
            self.assertEqual(session.close_owned(control, ["/dev/a", "/dev/b", "/dev/c", "/dev/gone"]),
                             {"/dev/a": "closed", "/dev/b": probe.SHARED_WINDOW, "/dev/c": "closed", "/dev/gone": "already closed"})
            owned = ["/dev/a", "/dev/b", "/dev/c", "/dev/gone"]
            self.assertEqual(control.closed, [("/dev/a", owned), ("/dev/c", owned)])

    def test_tabs_of_one_probe_window_close_together_once(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            session = self.session(directory, ["/dev/a", "/dev/b"])
            control = Windows({"/dev/a": "1", "/dev/b": "1"})
            self.assertEqual(session.close_owned(control, ["/dev/a", "/dev/b"]), {"/dev/a": "closed", "/dev/b": "closed"})
            self.assertEqual([tty for tty, _ in control.closed], ["/dev/a"])

    def test_a_tab_beside_the_helper_waits_for_the_helper_to_end(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            session = self.session(directory, ["/dev/a"], agent="/dev/helper")
            control = Windows({"/dev/a": "1", "/dev/helper": "1"})
            self.assertEqual(session.close_owned(control, ["/dev/a"]), {"/dev/a": "closes with the helper window"})
            self.assertEqual(control.closed, [])
            self.assertEqual(session.stop_agent(control), "closes itself")
            self.assertIn('set mine to {"/dev/a", "/dev/helper"}', (Path(directory) / "close.applescript").read_text(encoding="ascii"))

    def test_a_tab_that_gained_a_neighbour_since_the_listing_stays_open(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            session = self.session(directory, ["/dev/a"])
            control = Windows({"/dev/a": "1"}, says="shared")
            self.assertEqual(session.close_owned(control, ["/dev/a"]), {"/dev/a": probe.SHARED_WINDOW})


class ProbeTest(unittest.TestCase):
    def probe(self, directory: str, stop: Optional[BaseException] = None, **world_options: Any) -> tuple:
        root = Path(directory) / "session"
        world = FakeTerminal(root, **world_options)
        if stop is not None:
            world.press = mock.Mock(side_effect=stop)
        session = probe.Session(root, world, world)
        shown = io.StringIO()
        with mock.patch.object(probe, "time", Clock()):
            return world, session, probe.run_probe(session, world, world, ["shift-return", "return"], shown), shown.getvalue()

    def test_the_window_is_closed_when_the_keys_were_read(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            world, session, result, shown = self.probe(directory)
            self.assertEqual(result["keys"], {"shift-return": "0d", "return": "0d"})
            self.assertEqual((result["windows"], result["helper_window"]), ({result["tty"]: "closed"}, "closes itself"))
            self.assertEqual(list(world.tabs), [session.agent_tty()])
            self.assertEqual(shown.splitlines(), ["shift-return 0d", "return       0d"])

    def test_the_window_is_closed_when_the_run_is_stopped(self) -> None:
        for stop, said in ((KeyboardInterrupt(), "stopped by SIGINT"), (probe.Interrupted("stopped by SIGTERM"), "stopped by SIGTERM")):
            with self.subTest(stop=said), tempfile.TemporaryDirectory() as directory:
                world, session, result, _ = self.probe(directory, stop=stop)
                self.assertEqual((result["error"], result["keys"]), (said, {}))
                self.assertEqual(result["windows"], {result["tty"]: "closed"})
                self.assertEqual(list(world.tabs), [session.agent_tty()])

    def test_the_window_is_closed_when_the_probe_fails(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / "session"
            world = FakeTerminal(root)
            world.press = mock.Mock(side_effect=RuntimeError("broken"))
            session = probe.Session(root, world, world)
            with mock.patch.object(probe, "time", Clock()), self.assertRaisesRegex(RuntimeError, "broken"):
                probe.run_probe(session, world, world, ["return"], io.StringIO())
            self.assertEqual((list(world.tabs), world.close_calls), ([session.agent_tty()], ["/dev/ttys001"]))

    def test_a_probe_tab_in_the_users_window_is_left_open(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            world, _, result, _ = self.probe(directory, tabbing=True)
            self.assertEqual((result["windows"], result["helper_window"]), ({result["tty"]: probe.SHARED_WINDOW}, probe.SHARED_WINDOW))
            self.assertEqual((world.close_calls, world.tabs[world.user_tty]), ([], "Basic"))


@unittest.skipUnless(POSIX, "signals are sent to this process")
class SignalTest(unittest.TestCase):
    def test_sigterm_and_sigint_become_an_interruption_and_cleanup_is_shielded(self) -> None:
        before = {number: signal.getsignal(number) for number in probe.STOP_SIGNALS}
        for number, name in ((signal.SIGTERM, "SIGTERM"), (signal.SIGINT, "SIGINT")):
            with self.subTest(signal=name):
                with self.assertRaisesRegex(probe.Interrupted, "stopped by " + name):
                    with probe.interruptible():
                        os.kill(os.getpid(), number)
                        time.sleep(5)
                reached = []
                with probe.interruptible():
                    with probe.shielded():
                        os.kill(os.getpid(), number)
                        time.sleep(0.05)
                        reached.append("cleanup")
                    reached.append("after")
                self.assertEqual(reached, ["cleanup", "after"])
        self.assertEqual({number: signal.getsignal(number) for number in probe.STOP_SIGNALS}, before)


class TableTest(unittest.TestCase):
    def test_the_reimport_undo_cell_says_whether_undo_ran_defaults_import(self) -> None:
        def result(**undo: Any) -> Dict[str, Any]:
            return {"base": {"profile": "Basic", "mode": "default"},
                    "routes": {"reimport": {"current_tab": "0d", "new_window": "0d", "visible_differences": []}},
                    "undo": dict({"delete": {}, "differences": {}, "profiles_restored": True}, **undo)}
        self.assertEqual(probe.undo_cell("reimport", result(edited_preferences=True)),
                         "mapping taken out with `defaults import`; saved profiles as before")
        self.assertEqual(probe.undo_cell("reimport", result()), "undo ran no `defaults import`; saved profiles as before")
        self.assertEqual(probe.undo_cell("reimport", result(mapping_lost=["Basic"])),
                         "undo ran no `defaults import`; the Shift+Return mapping was missing from `Basic` after the delete; "
                         "saved profiles as before")

    def test_runs_are_listed_by_system_version_and_say_what_was_seen(self) -> None:
        def result(macos: str, **routes: Any) -> Dict[str, Any]:
            return {"system": {"macos": macos, "machine": "arm64"}, "routes": routes,
                    "automation": [{"origin": "agent", "ok": False, "timed_out": True, "seconds": 40.0, "err": "no answer"},
                                   {"origin": "harness", "ok": True, "timed_out": False, "seconds": 0.42, "err": ""}],
                    "undo": {"delete": {"Basic 1": "Terminal got an error: can't delete (-10000)"}, "left_in_preferences": ["Basic 1"],
                             "differences": {}, "profiles_restored": False, "edited_preferences": True,
                             "after_restart": {"quit": True, "profiles_restored": True}}}
        newer = result("26.6", **{"import": {"current_tab": "0d", "new_window": "", "dialogs": ["Terminal: Import (sheet)"],
                                             "imported_name": None, "replaced_in_place": True,
                                             "visible_differences": ["font name"], "stored_differences": ["Font", "rowCount"]},
                                  "switch": {"skipped": "nothing was imported"}})
        older = result("15.7.2", **{"import": {"current_tab": "0d", "new_window": None, "new_window_note": "the import opened no window",
                                                "dialogs": None, "imported_name": "Basic 1", "visible_differences": []},
                                    "switch": {"current_tab": "1b0d", "new_window": "1b0d", "visible_differences": [], "selection_restored": False},
                                    "reimport": {"current_tab": "0d", "new_window": "0d", "visible_differences": []}})
        rows = probe.render_table([newer, older]).splitlines()[2:]
        self.assertEqual([row.split(" | ")[0] for row in rows], ["| 15.7.2 (arm64)"] * 3 + ["| 26.6 (arm64)"] * 3)
        self.assertIn("| `0d` | not run: the import opened no window | none needed (`open` only); windows not inspected | kept | `Basic 1` | "
                      "`delete settings set` failed (Terminal got an error: can't delete (-10000)); still in the saved settings; "
                      "saved profiles differ; same after reopening Terminal |", rows[0])
        self.assertIn("| `1b 0d` | `1b 0d` | from inside Terminal: no answer in 40 s; none from the calling process (answered in 0.4 s) | kept | n/a | ", rows[1])
        self.assertIn("default and startup NOT set back", rows[1])
        self.assertIn("| `0d` | `0d` | ", rows[2])
        self.assertIn("mapping taken out with `defaults import`", rows[2])
        self.assertIn("| `0d` | nothing arrived | Terminal: Import (sheet) | changed: font name, Font | none: replaced in place | nothing to delete", rows[3])
        self.assertIn("not run: nothing was imported", rows[4])
        self.assertTrue(rows[5].endswith("| not run | | | | | |"), rows[5])


class CommandLineTest(unittest.TestCase):
    def run_script(self, *argv: str) -> subprocess.CompletedProcess:
        return subprocess.run([sys.executable, str(SCRIPT), *argv], capture_output=True, text=True, timeout=60)

    def test_the_experiment_does_not_start_without_the_confirmation(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            refused = self.run_script("reload-experiment", "--out", directory)
            self.assertEqual(refused.returncode, 2)
            self.assertIn("--real-terminal" if sys.platform == "darwin" else "macOS only", refused.stderr)
            self.assertEqual(os.listdir(directory), [])

    @unittest.skipUnless(sys.platform == "darwin", "the confirmation is checked on macOS")
    def test_the_default_profile_is_not_edited_without_set_default(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            refused = self.run_script("reload-experiment", "--real-terminal", "--base", "default", "--out", directory)
            self.assertEqual(refused.returncode, 2)
            self.assertIn("--set-default", refused.stderr)
            self.assertEqual(os.listdir(directory), [])

    def test_a_results_file_prints_as_the_table(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "results.json"
            probe.write_json(path, {"system": {"macos": "26.6", "machine": "arm64"}, "routes": {}, "error": "stopped early"})
            done = self.run_script("table", str(path))
            self.assertEqual(done.returncode, 0, done.stderr)
            self.assertEqual(done.stdout.count("not run: stopped early"), 3)


DEFAULT_KEY, STARTUP_KEY, PROFILES_KEY = probe.DEFAULT_KEY, probe.STARTUP_KEY, probe.PROFILES_KEY
KEY_MAP, SHIFT_RETURN, NEWLINE_SEQUENCE = probe.KEY_MAP, probe.SHIFT_RETURN, probe.NEWLINE_SEQUENCE


class RunnerOnlyTest(unittest.TestCase):
    def test_the_runner_commands_refuse_anywhere_but_a_github_macos_runner(self) -> None:
        with mock.patch.dict(os.environ, {}, clear=True):
            with self.assertRaisesRegex(probe.ProbeError, "GitHub macOS runner"):
                probe.require_runner()
        with mock.patch.dict(os.environ, {"GITHUB_ACTIONS": "true", "RUNNER_OS": "Linux"}, clear=True):
            with self.assertRaises(probe.ProbeError):
                probe.require_runner()
        with mock.patch.dict(os.environ, {"GITHUB_ACTIONS": "true", "RUNNER_OS": "macOS"}, clear=True):
            probe.require_runner()

    def test_a_runner_command_runs_nothing_on_this_machine(self) -> None:
        for argv in (["tcc-probe", "--real-terminal"], ["focus-probe", "--real-terminal"], ["fresh-probe"],
                     ["product-check", "--real-terminal", "--binary", sys.executable]):
            with self.subTest(command=argv[0]), tempfile.TemporaryDirectory() as directory:
                with mock.patch.object(probe, "require_macos"), mock.patch.dict(os.environ, {}, clear=True), \
                        mock.patch.object(probe.subprocess, "run") as run, mock.patch.object(probe.subprocess, "Popen") as popen:
                    self.assertEqual(probe.main([argv[0], "--out", str(Path(directory) / "out"), *argv[1:]]), 2)
                run.assert_not_called()
                popen.assert_not_called()


class FreshFactsTest(unittest.TestCase):
    def test_the_saved_and_the_built_in_profiles_are_described_without_guessing(self) -> None:
        settings = {DEFAULT_KEY: "Basic", STARTUP_KEY: "Basic",
                    PROFILES_KEY: {"Basic": {"name": "Basic"}, "Pro": {"name": "Pro", KEY_MAP: {SHIFT_RETURN: NEWLINE_SEQUENCE}}}}
        bundled = [{"file": "Basic.terminal", "name": "Basic", "maps_shift_return": False,
                    "RunCommandAsShell": None, "CommandString": None}]
        facts = probe.fresh_facts(settings, bundled)
        self.assertEqual(facts["saved_profiles"], ["Basic", "Pro"])
        self.assertTrue(facts["default_saved"])
        self.assertFalse(facts["default_maps_shift_return"])
        self.assertTrue(facts["bundled_has_default_name"])
        empty = probe.fresh_facts({}, [])
        self.assertEqual((empty["saved_profiles"], empty["default_saved"], empty["bundled_has_default_name"]), ([], False, False))

    def test_bundled_terminal_files_are_read_in_either_plist_format(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "Contents" / "Resources").mkdir(parents=True)
            profile = {"name": "Basic", KEY_MAP: {SHIFT_RETURN: NEWLINE_SEQUENCE}, "RunCommandAsShell": False}
            with (root / "Contents" / "Resources" / "Basic.terminal").open("wb") as handle:
                plistlib.dump(profile, handle, fmt=plistlib.FMT_BINARY)
            (root / "Contents" / "Resources" / "Broken.terminal").write_text("not a plist", encoding="utf-8")
            found = {item["file"]: item for item in probe.bundled_profiles(root)}
            self.assertEqual(found["Contents/Resources/Basic.terminal"]["name"], "Basic")
            self.assertTrue(found["Contents/Resources/Basic.terminal"]["maps_shift_return"])
            self.assertIn("unreadable", found["Contents/Resources/Broken.terminal"])


class SummaryTest(unittest.TestCase):
    def test_a_profile_has_the_same_summary_however_its_keys_were_written(self) -> None:
        first = {"name": "Basic (metacodes)", "font": b"\x00\x01", KEY_MAP: {SHIFT_RETURN: NEWLINE_SEQUENCE}}
        second = {KEY_MAP: {SHIFT_RETURN: NEWLINE_SEQUENCE}, "font": b"\x00\x01", "name": "Basic (metacodes)"}
        self.assertEqual(probe.summary_of(first), probe.summary_of(second))
        changed = dict(first, name="Pro (metacodes)")
        self.assertNotEqual(probe.summary_of(first), probe.summary_of(changed))
        self.assertIsNone(probe.summary_of(None))


class TccOutcomeTest(unittest.TestCase):
    def test_the_first_call_says_whether_it_was_answered_refused_or_left_hanging(self) -> None:
        self.assertEqual(probe.tcc_outcome({"ok": True, "seconds": 0.5, "timed_out": False, "err": ""}),
                         "no prompt: answered in 0.50 s")
        self.assertIn("no answer in 5 s", probe.tcc_outcome({"ok": False, "seconds": 5.0, "timed_out": True, "err": "x"}))
        self.assertEqual(probe.tcc_outcome({"ok": False, "seconds": 0.1, "timed_out": False, "err": "Not authorized (-1743)"}),
                         "refused: Not authorized (-1743)")


class ProductProblemsTest(unittest.TestCase):
    OTHER = {"return": "0d", "f5": "1b5b31353a7e", "shift-right": "1b5b313b3243", "option-left": "1b62"}

    def good(self) -> dict:
        probe_before = dict(self.OTHER, **{"shift-return": "0d"})
        probe_after = dict(self.OTHER, **{"shift-return": "1b0d"})
        return {
            "errors": [],
            "before": {"probe": probe_before, "untouched": "0d"},
            "setup": {"rc": 0, "out": "", "err": ""},
            "newline_state": "shift-enter",
            "diff_after_setup": {"added_profiles": ["Basic (metacodes)"], "removed_profiles": [], "changed_profiles": [],
                                 "changed_selection": [probe.DEFAULT_KEY, probe.STARTUP_KEY], "other_keys": []},
            "after": {"probe": probe_after, "new_window": "1b0d", "untouched": "0d"},
            "front_is_probe": True,
            "left_import_windows": [],
            "restore": {"rc": 0, "out": "", "err": ""},
            "restored": {"probe": "0d", "new_window": "0d", "untouched": "0d"},
            "diff_after_restore": {"added_profiles": [], "removed_profiles": [], "changed_profiles": [],
                                   "changed_selection": [], "other_keys": []},
        }

    def test_a_correct_run_has_no_problems(self) -> None:
        self.assertEqual(probe.product_problems(self.good()), [])

    def test_each_broken_expectation_is_named(self) -> None:
        seen = self.good()
        seen["after"]["probe"]["shift-return"] = "0d"
        seen["after"]["probe"]["f5"] = "00"
        seen["setup"]["rc"] = 1
        seen["newline_state"] = "ctrl-j"
        seen["diff_after_setup"]["added_profiles"] = []
        seen["left_import_windows"] = ["/dev/ttys009"]
        seen["front_is_probe"] = False
        seen["restored"]["new_window"] = "1b0d"
        seen["diff_after_restore"]["changed_profiles"] = ["Basic"]
        seen["errors"] = ["the window that sends AppleScript did not answer in 30 s"]
        problems = "\n".join(probe.product_problems(seen))
        for part in ("after setup, Shift+Return in the probe tab", "after setup, f5 in the probe tab",
                     "terminal-setup exit code", "--newline-state in the probe tab", "setup should add one profile",
                     "import opened a window", "front window after setup", "after restore, Shift+Return in the new window",
                     "saved profiles after restore still differ from before setup", "did not answer in 30 s"):
            self.assertIn(part, problems)

    def test_a_reopen_must_keep_the_copy_and_its_session_id(self) -> None:
        seen = self.good()
        seen["reopen"] = {"summary_same": False, "profile_same": True, "new_window": "1b0d"}
        seen["session_id"] = {"before": "A", "after": "B"}
        problems = "\n".join(probe.product_problems(seen))
        self.assertIn("summary after reopening", problems)
        self.assertIn("TERM_SESSION_ID of the restored tab after reopening", problems)

    def test_a_check_that_measured_nothing_says_so(self) -> None:
        self.assertIn("nothing was measured before the setup", "\n".join(probe.product_problems({"errors": []})))


ROUTE_DRY = (
    "Terminal: Apple Terminal.\n"
    "Adds a profile to Terminal and changes which profile this tab and new windows use:\n"
    '  "Basic (metacodes)": a copy of "Basic" with Shift+Return -> Esc+Return in its key map\n'
    "Dry run: nothing changed.\n"
)
LEGACY_DRY = "Terminal: Apple Terminal.\nDry run: nothing changed.\n"
COPY_NAME = "Basic (metacodes)"
OTHER_HEX = {"return": "0d", "f5": "1b5b31353a7e", "shift-right": "1b5b313b3243", "option-left": "1b62"}
FAKE_BINARY = """#!/bin/sh
here=$(dirname "$0")
dir=""
if [ "$1" = --state-dir ]; then dir="$2"; shift 2; fi
[ "$1" = terminal-setup ] || exit 2
shift
mode=apply
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) mode=dry ;;
    --restore) mode=restore ;;
    --newline-state) mode=newline ;;
    *) echo "unknown terminal-setup argument $1" >&2; exit 2 ;;
  esac
  shift
done
[ -n "$dir" ] || { echo "terminal-setup needs --state-dir before the command" >&2; exit 2; }
mkdir -p "$dir"
case $mode in
  dry)
    if [ -f "$here/dry-fail" ]; then echo "dry run failed" >&2; exit 1; fi
    cat "$here/dry.txt" ;;
  newline) if [ -f "$dir/applied" ]; then echo shift-enter; else echo ctrl-j; fi ;;
  apply)
    if [ ! -f "$here/noop-apply" ]; then touch "$dir/applied"; fi
    if [ -f "$here/fail-apply" ]; then echo "apply failed" >&2; exit 1; fi
    echo "Done." ;;
  restore)
    if [ -f "$here/fail-restore" ]; then echo "restore failed" >&2; exit 1; fi
    rm -f "$dir/applied"
    echo "Undone." ;;
esac
"""


class ProductTerminal:
    def __init__(self, root: Path, out: Path, dry: str, *flags: str) -> None:
        self.state = out / "state"
        self.binary = root / "metacodes"
        self.binary.write_text(FAKE_BINARY, encoding="utf-8")
        self.binary.chmod(0o755)
        (root / "dry.txt").write_text(dry, encoding="utf-8")
        for flag in flags:
            (root / flag).touch()
        self.profiles: Dict[str, Dict[str, Any]] = {"Basic": {"name": "Basic"}}
        self.default = "Basic"
        self.startup = "Basic"
        self.tabs: Dict[str, Dict[str, Any]] = {}
        self.recorders: Dict[str, Path] = {}
        self.helper: Optional[str] = None
        self.events: List[str] = []
        self.violations: List[str] = []
        self.tab_lines: List[tuple] = []
        self.running = True
        self.front: Optional[str] = None
        self.at_quit: List[str] = []
        self.fail_setup = False
        self.fail_type = False
        self.fail_delete = False
        self.refuse_restore = False
        self.refuse_focus = False
        self.refuse_select = False
        self.refuse_export: set = set()
        self.counter = 0

    def new_tab(self, profile: str) -> str:
        self.counter += 1
        tty = "/dev/ttyfake%d" % self.counter
        self.tabs[tty] = {"profile": profile, "closed": False}
        return tty

    def new_recorder(self, tty: str, session: Path) -> None:
        number = len(list(session.glob("slot-*"))) + 1
        path = session / ("slot-%d" % number)
        path.mkdir(parents=True)
        (path / "keys.jsonl").touch()
        probe.write_json(path / "ready.json", {"slot": number, "tty": tty, "pid": 0})
        self.recorders[tty] = path
        threading.Thread(target=self.record_until_stopped, args=(path, session), daemon=True).start()

    def record_until_stopped(self, path: Path, session: Path) -> None:
        while not ((path / "stop").exists() or probe.recorders_stopped(session)):
            time.sleep(0.02)
        probe.write_json(path / "done.json", {"at": time.time()})

    def helper_closes_when_stopped(self, tty: str, session: Path) -> None:
        while not (session / "stop").exists():
            time.sleep(0.02)
        time.sleep(0.8)
        self.tabs[tty]["closed"] = True
        self.events.append("helper closed")

    def open(self, path: Optional[Path]) -> None:
        if path is None:
            self.running = True
            self.events.append("reopen")
            for profile in self.at_quit or [self.default]:
                self.new_tab(profile)
            return
        if path.suffix == ".terminal":
            name = path.stem
            self.profiles[name] = {"name": name}
            self.new_tab(name)
            self.events.append("import %s" % name)
            return
        session = path.parent
        if "agent --session" in path.read_text(encoding="utf-8"):
            tty = self.new_tab(self.default)
            probe.write_json(session / "agent.json", {"tty": tty, "pid": 0})
            self.helper = tty
            threading.Thread(target=self.helper_closes_when_stopped, args=(tty, session), daemon=True).start()
            self.events.append("helper")
            return
        tty = self.new_tab(self.default)
        self.new_recorder(tty, session)
        self.events.append("window %s" % tty)

    def settings(self) -> Dict[str, Any]:
        return {probe.DEFAULT_KEY: self.default, probe.STARTUP_KEY: self.startup,
                probe.PROFILES_KEY: copy.deepcopy(self.profiles)}

    def load(self, settings: Dict[str, Any]) -> None:
        self.profiles = copy.deepcopy(settings[probe.PROFILES_KEY])
        self.default = settings[probe.DEFAULT_KEY]
        self.startup = settings[probe.STARTUP_KEY]

    def inventory(self) -> probe.Inventory:
        tabs = {tty: tab["profile"] for tty, tab in self.tabs.items() if not tab["closed"]}
        return probe.Inventory(default=self.default, startup=self.startup, profiles=sorted(self.profiles),
                               tabs=tabs, windows={tty: tty for tty in tabs})

    def run_in_tab(self, tty: str, line: str) -> probe.Answer:
        tab = self.tabs.get(tty)
        if tab is None or tab["closed"]:
            return probe.Answer(False, "", "no such tab", 0.0, False, "harness")
        self.tab_lines.append((tty, line))
        if "--restore" in line and self.refuse_restore:
            return probe.Answer(False, "", "refused for the test", 0.0, False, "harness")
        if "terminal-setup" in line:
            recorder = self.recorders.get(tty)
            if recorder is not None and not (recorder / "done.json").exists():
                self.violations.append("terminal-setup ran in %s while its recorder was running" % tty)
            if self.fail_setup and not any(flag in line for flag in ("--dry-run", "--restore", "--newline-state")):
                return probe.Answer(False, "", "refused for the test", 0.0, False, "harness")
        if "record --session" in line:
            argv = shlex.split(line)
            self.new_recorder(tty, Path(argv[argv.index("--session") + 1]))
            return probe.Answer(True, "ok", "", 0.0, False, "harness")
        subprocess.run(["/bin/sh", "-c", line], capture_output=True, text=True,
                       env=dict(os.environ, TERM_SESSION_ID="fake-session"))
        if "terminal-setup" in line:
            self.after_binary(tty, line)
        return probe.Answer(True, "ok", "", 0.0, False, "harness")

    def after_binary(self, tty: str, line: str) -> None:
        if "--dry-run" in line or "--newline-state" in line:
            return
        applied = (self.state / "applied").exists()
        if "--restore" in line:
            if not applied:
                self.profiles.pop(COPY_NAME, None)
                self.default = self.startup = "Basic"
                for other in self.tabs.values():
                    if other["profile"] == COPY_NAME:
                        other["profile"] = "Basic"
                self.events.append("restore")
            return
        if applied:
            self.profiles[COPY_NAME] = {"name": COPY_NAME, probe.KEY_MAP: {probe.SHIFT_RETURN: probe.NEWLINE_SEQUENCE}}
            self.default = self.startup = COPY_NAME
            self.tabs[tty]["profile"] = COPY_NAME
            self.events.append("apply")

    def close(self, tty: str, owned: Sequence[str]) -> probe.Answer:
        tab = self.tabs.get(tty)
        if tab is not None and not tab["closed"]:
            tab["closed"] = True
            self.events.append("close %s" % tty)
        return probe.Answer(True, "closed", "", 0.0, False, "harness")

    def switch(self, tty: str, profile: str) -> probe.Answer:
        tab = self.tabs.get(tty)
        if tab is None or tab["closed"]:
            return probe.Answer(False, "", "no such tab", 0.0, False, "harness")
        tab["profile"] = profile
        self.events.append("switch %s" % profile)
        return probe.Answer(True, profile, "", 0.0, False, "harness")

    def select(self, default: str, startup: str) -> probe.Answer:
        if self.refuse_select or default not in self.profiles or startup not in self.profiles:
            return probe.Answer(False, "", "no such profile", 0.0, False, "harness")
        self.default, self.startup = default, startup
        self.events.append("select %s" % default)
        return probe.Answer(True, "%s\t%s" % (default, startup), "", 0.0, False, "harness")

    def delete(self, name: str) -> probe.Answer:
        if self.fail_delete:
            raise probe.ProbeError("delete refused for the test")
        self.profiles.pop(name, None)
        self.events.append("delete %s" % name)
        return probe.Answer(True, "ok", "", 0.0, False, "harness")

    def quit(self) -> Dict[str, Any]:
        if self.helper is not None and not self.tabs[self.helper]["closed"]:
            self.violations.append("quit while the helper window was open")
        self.at_quit = [tab["profile"] for tty, tab in self.tabs.items() if not tab["closed"] and tty != self.helper]
        for tty, tab in self.tabs.items():
            recorder = self.recorders.get(tty)
            if not tab["closed"] and recorder is not None and not (recorder / "done.json").exists():
                self.violations.append("quit while the recorder in %s was running" % tty)
            tab["closed"] = True
        self.running = False
        self.events.append("quit")
        return {"ok": True, "out": "", "err": "", "seconds": 0.0, "timed_out": False}


class ProductTools(probe.Tools):
    def __init__(self, fake: ProductTerminal) -> None:
        super().__init__()
        self.fake = fake

    def open_in_terminal(self, path: Optional[Path]) -> None:
        self.fake.open(path)

    def as_xml(self, path: Path) -> bool:
        return True

    def system(self) -> Dict[str, str]:
        return {"macos": "15.0", "build": "fake", "machine": "arm64", "terminal": "fake"}

    def terminal_running(self) -> bool:
        return self.fake.running

    def quit_terminal(self, path: Path) -> Dict[str, Any]:
        return self.fake.quit()


class ProductKeys:
    name = "fake"
    wait = 0.05

    def __init__(self, fake: ProductTerminal) -> None:
        self.fake = fake

    def press(self, key: Any, slot: Any) -> str:
        names = {value: name for name, value in probe.KEYS.items()}
        if (slot.path / "done.json").exists():
            return ""
        tab = self.fake.tabs.get(slot.tty, {})
        if names[key] == "shift-return":
            hexed = "1b0d" if tab.get("profile") == COPY_NAME else "0d"
        else:
            hexed = OTHER_HEX[names[key]]
        with (slot.path / "keys.jsonl").open("a", encoding="utf-8") as handle:
            handle.write(json.dumps({"at": time.time(), "hex": hexed}) + "\n")
        return ""

    def dialogs(self) -> List[str]:
        return []

    def run(self, name: str, source: str, timeout: float = 20.0) -> Dict[str, Any]:
        if self.fake.fail_type:
            raise probe.ProbeError("typing refused for the test")
        return {"ok": True, "out": "", "err": "", "seconds": 0.0, "timed_out": False}


class ProductScripts:
    def __init__(self, fake: ProductTerminal) -> None:
        self.fake = fake
        self.aborting = False

    def abort(self) -> None:
        self.aborting = True

    def ask(self, name: str, source: str) -> probe.Answer:
        text = (self.fake.front or "") if name == "front" else ""
        return probe.Answer(True, text, "", 0.0, False, "harness")


class ProductControl:
    def __init__(self, fake: ProductTerminal) -> None:
        self.fake = fake
        self.scripts = ProductScripts(fake)

    def inventory(self) -> probe.Inventory:
        return self.fake.inventory()

    def focus(self, tty: str, title: str) -> probe.Answer:
        if self.fake.refuse_focus:
            return probe.Answer(False, "", "refused for the test", 0.0, False, "harness")
        self.fake.front = tty
        return probe.Answer(True, "ok", "", 0.0, False, "harness")

    def run_in_tab(self, tty: str, line: str) -> probe.Answer:
        return self.fake.run_in_tab(tty, line)

    def close(self, tty: str, owned: Sequence[str]) -> probe.Answer:
        return self.fake.close(tty, owned)

    def switch(self, tty: str, profile: str) -> probe.Answer:
        return self.fake.switch(tty, profile)

    def select(self, default: str, startup: str) -> probe.Answer:
        return self.fake.select(default, startup)

    def delete(self, name: str) -> probe.Answer:
        return self.fake.delete(name)


class ProductPrefs:
    def __init__(self, fake: ProductTerminal) -> None:
        self.fake = fake
        self.replaced: List[Dict[str, Any]] = []

    def export(self, path: Path) -> Dict[str, Any]:
        if path.name in self.fake.refuse_export:
            raise probe.ProbeError("export refused for the test")
        return self.fake.settings()

    def replace(self, settings: Dict[str, Any], path: Path) -> None:
        self.replaced.append(copy.deepcopy(settings))
        self.fake.events.append("defaults import")
        self.fake.load(settings)


class ProductFlowTest(unittest.TestCase):
    def setUp(self) -> None:
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.out = self.root / "out"
        self.out.mkdir()

    def build(self, dry: str, *flags: str) -> None:
        (self.root / "bin").mkdir()
        self.fake = ProductTerminal(self.root / "bin", self.out, dry, *flags)
        self.tools = ProductTools(self.fake)
        self.session = probe.Session(self.out / "session", self.tools, ProductKeys(self.fake))
        self.control = ProductControl(self.fake)
        self.prefs = ProductPrefs(self.fake)

    def product(self, reopen: bool = False) -> Dict[str, Any]:
        return probe.product_facts(self.fake.binary, self.out, self.tools, reopen, self.session, self.control, self.prefs)

    def assert_no_tabs_open(self) -> None:
        deadline = time.time() + 5.0
        while time.time() < deadline and any(not tab["closed"] for tab in self.fake.tabs.values()):
            time.sleep(0.05)
        self.assertEqual([tty for tty, tab in self.fake.tabs.items() if not tab["closed"]], [])

    def test_the_dry_run_runs_in_a_tab_with_its_own_state_dir_and_reports_not_wired(self) -> None:
        self.build(LEGACY_DRY)
        facts = self.product()
        self.assertTrue(facts["status"].startswith("not wired"), facts["status"])
        self.assertEqual((facts["problems"], probe.product_exit(facts)), ([], 0))
        dry = [line for _, line in self.fake.tab_lines if "--dry-run" in line]
        self.assertEqual(len(dry), 1)
        self.assertIn(str(self.out / "state"), dry[0])
        self.assertIn("Dry run: nothing changed", facts["seen"]["dry_run"]["out"])
        self.assertEqual(sorted(self.fake.profiles), ["Basic"])
        self.assertEqual(self.fake.violations, [])

    def test_a_route_two_binary_is_checked_through_the_tab_and_leaves_nothing_behind(self) -> None:
        self.build(ROUTE_DRY)
        facts = self.product()
        self.assertEqual(facts["problems"], [], facts["problems"])
        self.assertEqual(facts["status"], "wired: 0 problem(s)")
        self.assertEqual(probe.product_exit(facts), 0)
        setup_lines = [line for _, line in self.fake.tab_lines if "terminal-setup" in line]
        self.assertTrue(setup_lines)
        self.assertTrue(all(line.index("--state-dir") < line.index("terminal-setup") for line in setup_lines), setup_lines)
        self.assertTrue(all(str(self.out / "state") in line for line in setup_lines))
        self.assertEqual(facts["seen"]["after"]["probe"]["shift-return"], "1b0d")
        self.assertEqual(facts["seen"]["restored"]["probe"], "0d")
        self.assertEqual(sorted(self.fake.profiles), ["Basic"])
        self.assertEqual(self.fake.violations, [])

    def test_a_dry_run_that_exits_non_zero_is_a_problem_not_not_wired(self) -> None:
        self.build(ROUTE_DRY, "dry-fail")
        facts = self.product()
        self.assertEqual(probe.product_exit(facts), 1)
        self.assertIn("terminal-setup --dry-run exited 1", "\n".join(facts["problems"]))
        self.assertFalse(facts["status"].startswith("not wired"), facts["status"])

    def test_a_check_that_finds_a_defect_exits_with_1(self) -> None:
        self.build(ROUTE_DRY, "noop-apply")
        facts = self.product()
        self.assertEqual(probe.product_exit(facts), 1)
        text = "\n".join(facts["problems"])
        self.assertIn("after setup, Shift+Return in the probe tab", text)
        self.assertIn("--newline-state in the probe tab", text)

    def test_reopen_stops_recorders_and_closes_windows_before_quitting_and_closes_the_restored_tab(self) -> None:
        self.build(ROUTE_DRY)
        facts = self.product(reopen=True)
        self.assertEqual(facts["problems"], [], facts["problems"])
        quit_at = self.fake.events.index("quit")
        self.assertTrue(any(event.startswith("close ") for event in self.fake.events[:quit_at]))
        self.assertTrue(facts["seen"]["reopen"]["restored_tab"])
        self.assertEqual(self.fake.violations, [])
        self.assertEqual([tty for tty, tab in self.fake.tabs.items() if not tab["closed"]], [])

    def test_a_failed_restore_is_undone_inside_terminal_before_the_saved_settings_are_put_back(self) -> None:
        self.build(ROUTE_DRY, "fail-restore")
        facts = self.product()
        self.assertEqual([tab["profile"] for tab in self.fake.tabs.values() if not tab["closed"]].count(COPY_NAME), 0)
        self.assertEqual(sorted(self.fake.profiles), ["Basic"])
        self.assertEqual((self.fake.default, self.fake.startup), ("Basic", "Basic"))
        last_switch = max(index for index, event in enumerate(self.fake.events) if event.startswith("switch "))
        self.assertLess(last_switch, self.fake.events.index("defaults import"))
        self.assertEqual(facts["seen"]["rollback"]["errors"], [])
        self.assertTrue(facts["seen"]["rollback"]["in_terminal"])
        self.assertEqual(self.prefs.replaced[0], {probe.DEFAULT_KEY: "Basic", probe.STARTUP_KEY: "Basic",
                                                  probe.PROFILES_KEY: {"Basic": {"name": "Basic"}}})

    def test_a_rollback_step_that_fails_is_recorded_and_the_rest_still_runs(self) -> None:
        self.build(ROUTE_DRY, "fail-restore")
        self.fake.fail_delete = True
        facts = self.product()
        rollback = facts["seen"]["rollback"]
        self.assertIn("delete refused for the test", "\n".join(rollback["errors"]))
        self.assertTrue(any(event.startswith("switch ") for event in self.fake.events))
        self.assertIn("defaults import", self.fake.events)
        self.assertFalse(rollback["in_terminal"])
        self.assertIn("rolled back with defaults import", "\n".join(facts["problems"]))
        self.assertEqual([tab["profile"] for tab in self.fake.tabs.values() if not tab["closed"]].count(COPY_NAME), 0)

    def test_a_setup_that_stops_halfway_gets_a_cleanup_restore_in_a_stopped_window(self) -> None:
        self.build(ROUTE_DRY, "fail-apply")
        facts = self.product()
        self.assertIn("terminal-setup exited 1 in the probe tab", "\n".join(facts["problems"]))
        self.assertEqual(facts["seen"]["cleanup_restore"]["restore"]["rc"], 0)
        self.assertNotIn("rollback", facts["seen"]["cleanup_restore"])
        self.assertEqual(sorted(self.fake.profiles), ["Basic"])
        self.assertEqual(self.fake.violations, [])

    def test_a_failed_restore_is_rolled_back_to_the_saved_settings(self) -> None:
        self.build(ROUTE_DRY, "fail-restore")
        facts = self.product()
        initial = {probe.DEFAULT_KEY: "Basic", probe.STARTUP_KEY: "Basic", probe.PROFILES_KEY: {"Basic": {"name": "Basic"}}}
        self.assertEqual(self.prefs.replaced[0], initial)
        self.assertEqual(sorted(self.fake.profiles), ["Basic"])
        text = "\n".join(facts["problems"])
        self.assertIn("they were put back inside Terminal", text)
        self.assertIn("terminal-setup --restore exit code", text)
        self.assertNotIn("cleanup_restore", facts["seen"])
        self.assertEqual(len(self.prefs.replaced), 1)

    def test_wind_up_tells_every_script_channel_to_abort_after_an_error(self) -> None:
        self.build(ROUTE_DRY)
        self.fake.fail_setup = True
        facts = self.product()
        self.assertIn("refused for the test", "\n".join(facts["problems"]))
        self.assertTrue(self.control.scripts.aborting)
        self.assertEqual(sorted(self.fake.profiles), ["Basic"])

    def test_a_cleanup_restore_that_fails_still_rolls_back_and_closes_its_window(self) -> None:
        self.build(ROUTE_DRY)
        self.fake.fail_setup = True
        self.fake.refuse_restore = True
        facts = self.product()
        cleanup = facts["seen"]["cleanup_restore"]
        self.assertIn("refused for the test", cleanup["error"])
        self.assertIn("rollback", cleanup)
        self.assertTrue(cleanup["window"])
        self.assertEqual(set(cleanup["window"].values()), {"closed"})
        self.assert_no_tabs_open()
        self.assertTrue(all((path / "done.json").exists() for path in self.fake.recorders.values()))
        text = "\n".join(facts["problems"])
        self.assertIn("the cleanup restore did not finish:", text)
        self.assertIn("refused for the test", text)
        self.assertNotIn("left the saved settings changed", text)

    def test_a_cleanup_restore_whose_export_fails_still_rolls_back_and_closes_its_window(self) -> None:
        self.build(ROUTE_DRY)
        self.fake.fail_setup = True
        self.fake.refuse_export = {"after-cleanup.plist"}
        facts = self.product()
        cleanup = facts["seen"]["cleanup_restore"]
        self.assertIn("export refused for the test", cleanup["error"])
        self.assertIn("rollback", cleanup)
        self.assertEqual(set(cleanup["window"].values()), {"closed"})
        self.assert_no_tabs_open()
        self.assertEqual(sorted(self.fake.profiles), ["Basic"])

    def test_a_rollback_whose_steps_fail_inside_terminal_is_finished_with_defaults_import(self) -> None:
        self.build(ROUTE_DRY, "fail-restore")
        self.fake.refuse_select = True
        facts = self.product()
        rollback = facts["seen"]["rollback"]
        self.assertFalse(rollback["in_terminal"])
        self.assertTrue(rollback["needed"])
        self.assertIn("select", "\n".join(rollback["errors"]))
        self.assertEqual(len(self.prefs.replaced), 1)
        self.assertIn("rolled back with defaults import", "\n".join(facts["problems"]))

    def test_the_focus_probe_asks_terminal_from_inside_it_within_a_bounded_time(self) -> None:
        calls: List[str] = []
        captured: Dict[str, Any] = {}

        def fake_start(self_session: Any, scripts: Any) -> bool:
            calls.append("start_agent")
            captured["scripts"] = scripts
            return True

        def fake_run(out: Path, tools: Any, session: Any, control: Any, prefs: Any) -> Dict[str, Any]:
            calls.append("run_focus")
            captured["control"] = control
            return {}

        def fake_stop(self_session: Any, control: Any, final: Any = None) -> str:
            calls.append("stop_agent")
            return "closes itself"

        self.build(ROUTE_DRY)
        with mock.patch.object(probe, "require_macos"), mock.patch.object(probe, "require_runner"), \
                mock.patch.object(probe, "require_real"), mock.patch.object(probe, "Tools", lambda: self.tools), \
                mock.patch.object(probe.Session, "start_agent", fake_start), \
                mock.patch.object(probe.Session, "stop_agent", fake_stop), \
                mock.patch.object(probe, "run_focus", fake_run), mock.patch("sys.stdout", io.StringIO()):
            self.assertEqual(probe.main(["focus-probe", "--real-terminal", "--out", str(self.out)]), 0)
        self.assertEqual(calls, ["start_agent", "run_focus", "stop_agent"])
        scripts = captured["control"].scripts
        self.assertEqual(scripts.origins, ["agent", "harness"])
        self.assertLessEqual(scripts.first_timeout + scripts.grace, probe.FOCUS_LIMIT + probe.FOCUS_GRACE)

    def test_a_focus_refused_on_its_first_call_removes_its_description_file_and_window(self) -> None:
        self.build(ROUTE_DRY)
        self.fake.refuse_focus = True
        written: List[Path] = []
        original = probe.write_document

        def recording(path: Path, profile: Dict[str, Any], tools: Any) -> None:
            original(path, profile, tools)
            written.append(path)

        with mock.patch.object(probe, "write_document", recording):
            with self.assertRaisesRegex(probe.ProbeError, "would not bring the probe window forward"):
                probe.run_focus(self.out, self.tools, self.session, self.control, self.prefs)
        self.assertEqual(len(written), 1)
        self.assertFalse(written[0].exists())
        self.assertEqual(sorted(self.fake.profiles), ["Basic"])
        self.assert_no_tabs_open()
        self.assertTrue((self.out / "focus.json").exists())

    def test_focus_probe_leaves_no_window_profile_or_document_when_the_run_fails(self) -> None:
        self.build(ROUTE_DRY)
        self.fake.fail_type = True
        with self.assertRaises(probe.ProbeError):
            probe.run_focus(self.out, self.tools, self.session, self.control, self.prefs)
        self.assertEqual(sorted(self.fake.profiles), ["Basic"])
        self.assertEqual([tty for tty, tab in self.fake.tabs.items() if not tab["closed"]], [])
        self.assertEqual(list((self.out / "import").glob("*.terminal")), [])
        self.assertTrue((self.out / "focus.json").exists())


PLAIN_HEX_FOR_TEST = "0d"


class TccOrderTest(unittest.TestCase):
    def test_the_tcc_probe_refuses_to_run_while_terminal_is_already_running(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "bin").mkdir()
            fake = ProductTerminal(root / "bin", root / "out", LEGACY_DRY)
            fake.running = True
            with mock.patch.object(probe, "require_macos"), mock.patch.object(probe, "require_runner"), \
                    mock.patch.object(probe, "Tools", lambda: ProductTools(fake)), \
                    mock.patch.object(probe.subprocess, "run") as run:
                self.assertEqual(probe.main(["tcc-probe", "--real-terminal", "--out", str(root / "out" / "tcc")]), 2)
            run.assert_not_called()

    def test_the_tcc_probe_records_the_steps_that_ran_before_it(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "fresh").mkdir()
            (root / "bin").mkdir()
            fake = ProductTerminal(root / "bin", root / "out", LEGACY_DRY)
            fake.running = False
            done = subprocess.CompletedProcess([], 0, "Successfully reset", "")

            def tccutil_only(argv: Any, **kwargs: Any) -> Any:
                if argv[0] != "/usr/bin/tccutil":
                    raise AssertionError("only tccutil may run here: %r" % (argv,))
                return done

            with mock.patch.object(probe, "require_macos"), mock.patch.object(probe, "require_runner"), \
                    mock.patch.object(probe, "Tools", lambda: ProductTools(fake)), \
                    mock.patch.object(probe.Session, "start_agent", lambda self, scripts: False), \
                    mock.patch.object(probe.subprocess, "run", tccutil_only), \
                    mock.patch("sys.stdout", io.StringIO()):
                self.assertEqual(probe.main(["tcc-probe", "--real-terminal", "--out", str(root / "tcc")]), 0)
            recorded = read_json_file(root / "tcc" / "tcc.json")
            self.assertEqual(recorded["siblings_at_start"], ["bin", "fresh"])
            self.assertFalse(recorded["terminal_running_at_start"])
            self.assertEqual(recorded["reset"]["rc"], 0)

    def test_the_workflow_runs_the_tcc_probe_before_any_other_probe_opens_terminal(self) -> None:
        text = (Path(probe.__file__).resolve().parents[1] / ".github" / "workflows" / "apple-terminal-keys.yml").read_text(encoding="utf-8")
        tcc = text.index("tcc-probe --real-terminal")
        for launcher in ("probe --key", "reload-experiment", "focus-probe", "product-check"):
            self.assertLess(tcc, text.index(launcher), launcher)


class RollbackProblemTest(unittest.TestCase):
    RESTORED = {"added_profiles": [], "removed_profiles": [], "changed_profiles": [], "changed_selection": [], "other_keys": []}
    STILL = {"added_profiles": ["Basic (metacodes)"], "removed_profiles": [], "changed_profiles": [],
             "changed_selection": [probe.DEFAULT_KEY], "other_keys": []}
    BEFORE = {"untouched": PLAIN_HEX_FOR_TEST, "probe": {"shift-return": PLAIN_HEX_FOR_TEST, "return": PLAIN_HEX_FOR_TEST,
                                                       "f5": "1b5b31353a7e", "shift-right": "1b5b313b3243", "option-left": "1b62"}}

    def test_settings_put_back_inside_terminal_are_reported_as_such(self) -> None:
        seen = {"errors": [], "wired": True, "before": self.BEFORE, "rollback": {"diff": self.RESTORED, "needed": True, "in_terminal": True}}
        self.assertIn("they were put back inside Terminal", "\n".join(probe.product_problems(seen)))

    def test_settings_that_needed_defaults_import_are_reported_as_such(self) -> None:
        seen = {"errors": [], "wired": True, "before": self.BEFORE, "rollback": {"diff": self.RESTORED, "needed": True, "in_terminal": False}}
        self.assertIn("they were rolled back with defaults import", "\n".join(probe.product_problems(seen)))

    def test_settings_still_different_after_the_rollback_are_reported_as_such(self) -> None:
        seen = {"errors": [], "wired": True, "before": self.BEFORE, "rollback": {"diff": self.STILL, "needed": True, "in_terminal": False}}
        self.assertIn("still differ from before setup after the rollback", "\n".join(probe.product_problems(seen)))

    def test_a_rollback_that_changed_nothing_adds_no_message_of_its_own(self) -> None:
        seen = {"errors": [], "wired": True, "before": self.BEFORE, "rollback": {"diff": self.RESTORED, "needed": False, "in_terminal": True}}
        self.assertEqual(probe.product_problems(seen), [])

    def test_a_cleanup_that_restored_the_settings_is_not_reported(self) -> None:
        seen = {"errors": [], "wired": True, "before": self.BEFORE, "cleanup_restore": {"restore": {"rc": 0}, "diff": self.RESTORED, "window": {}}}
        self.assertEqual(probe.product_problems(seen), [])

    def test_a_cleanup_that_failed_and_rolled_back_says_so_once_and_names_the_window(self) -> None:
        seen = {"errors": [], "wired": True, "before": self.BEFORE,
                "cleanup_restore": {"error": "refused for the test", "window": {"/dev/ttys009": "timed out"},
                                    "rollback": {"diff": self.RESTORED, "needed": True, "in_terminal": True}}}
        text = "\n".join(probe.product_problems(seen))
        self.assertIn("the cleanup restore did not finish: refused for the test", text)
        self.assertIn("the cleanup window on /dev/ttys009 did not close: timed out", text)
        self.assertNotIn("left the saved settings changed", text)


class TypingScriptFrontTest(unittest.TestCase):
    def test_the_front_application_is_checked_before_the_first_key(self) -> None:
        text = probe.typing_script(["mkf1"], 0.4)
        self.assertLess(text.index('frontName is not "Terminal"'), text.index("keystroke"))


@unittest.skipUnless(POSIX, "a shell stands in for the tab")
class RunInWindowTest(unittest.TestCase):
    class ShellTab:
        def run_in_tab(self, tty: str, line: str) -> probe.Answer:
            done = subprocess.run(["/bin/sh", "-c", line], capture_output=True, text=True)
            return probe.Answer(done.returncode == 0, "ok", done.stderr, 0.0, False, "harness")

    def test_the_exit_code_and_the_output_come_back_through_the_tab(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            out = Path(directory) / "run" / "result.txt"
            result = probe.run_in_window(self.ShellTab(), "/dev/ttys001", ["/bin/sh", "-c", "echo 'a b'; exit 3"], out, timeout=20)
            self.assertEqual(result, {"rc": 3, "out": "a b"})
            self.assertEqual(probe.run_in_window(self.ShellTab(), "/dev/ttys001", ["/bin/sh", "-c", "true"], out, timeout=20)["rc"], 0)


class TypingScriptTest(unittest.TestCase):
    def test_each_marker_is_typed_as_quoted_text_with_a_pause(self) -> None:
        text = probe.typing_script(["mkf1", 'a"b\\c'], 0.4)
        self.assertIn('tell application "System Events"', text)
        self.assertIn('keystroke "mkf1"', text)
        self.assertIn('keystroke "a\\"b\\\\c"', text)
        self.assertEqual(text.count("delay 0.4"), 2)


def read_json_file(path: Path) -> Any:
    return json.loads(path.read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
