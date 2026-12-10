from __future__ import annotations

import io
import json
import os
import plistlib
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from typing import Any, Dict, List, Optional
from unittest import mock

from scripts import apple_terminal_keys as probe

SCRIPT = Path(probe.__file__).resolve()
BUILTIN = {"F708": "\x1b[15~", "$F703": "\x1b[1;2C"}
POSIX = os.name == "posix"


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
                       probe.dialogs_script(), probe.close_script(2), probe.QUIT_KEY_SCRIPT):
            source.encode("ascii")

    def test_no_variable_takes_a_word_the_applications_define(self) -> None:
        taken = {"front", "back", "middle", "title", "name", "contents", "tab", "window", "index", "id", "selected", "history"}
        sources = (probe.inventory_script(), probe.profile_look_script("a"), probe.tab_look_script("/dev/ttys001"),
                   probe.new_window_script("x", "a"), probe.selection_script("a", "b"), probe.delete_script("a"),
                   probe.dialogs_script(), probe.close_script(2), probe.QUIT_KEY_SCRIPT, probe.key_script(probe.KEYS["return"], 1))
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

    def test_answers_are_parsed(self) -> None:
        found = probe.parse_inventory("default\tBasic\nstartup\tPro\nprofile\tBasic\nprofile\tPro\nprofile\tBasic\n"
                                      "tab\t12\t/dev/ttys001\tBasic\ntab\t14\t/dev/ttys002\tPro\nnoise\n")
        self.assertEqual((found.default, found.startup, found.profiles), ("Basic", "Pro", ["Basic", "Pro", "Basic"]))
        self.assertEqual(found.tabs, {"/dev/ttys001": "Basic", "/dev/ttys002": "Pro"})
        self.assertEqual(probe.parse_look("background color\t0,0,0\nfont name\tSF Mono\nnoise"),
                         {"background color": "0,0,0", "font name": "SF Mono"})
        self.assertEqual(probe.parse_dialogs("Terminal\tAXStandardWindow\t0\tboyang\nTerminal\tAXStandardWindow\t1\tboyang\n"
                                             "Terminal\tAXDialog\t0\tImport\nUserNotificationCenter\tAXSystemDialog\t0\t\n"),
                         ["Terminal: boyang (sheet)", "Terminal: Import", "UserNotificationCenter: AXSystemDialog"])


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
            scripts = probe.Scripts(root / "session", probe.Tools(osascript=osascript), ["agent", "harness"],
                                    first_timeout=3.0, timeout=3.0, grace=0.1)
            answer = scripts.ask("inventory", "x\n")
            self.assertEqual((answer.ok, answer.origin, scripts.chosen, scripts.origins), (True, "harness", "harness", ["harness"]))
            self.assertEqual([(attempt["origin"], attempt["ok"], attempt["timed_out"]) for attempt in scripts.attempts],
                             [("agent", False, True), ("harness", True, False)])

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


class FakeTerminal:
    name = "fake"
    wait = 1.0
    terminal = Path("/nonexistent/Terminal.app")
    python = "python3"
    screencapture = "screencapture"

    def __init__(self, session: Path, automation: bool = True, writes_back: bool = False) -> None:
        self.session = session
        self.automation = automation
        self.writes_back = writes_back
        self.presses = 0
        self.replaced = 0
        self.refuse_from: Optional[int] = None
        self.locked = False
        self.live: Dict[str, Dict[str, Any]] = {
            "Basic": {"name": "Basic", "look": "plain"}, "Pro": {"name": "Pro", "look": "dark"}}
        self.default = "Basic"
        self.startup = "Basic"
        self.saved: Dict[str, Any] = {}
        self.tabs: Dict[str, str] = {}
        self.recorders: Dict[str, Path] = {}
        self.focused: Optional[str] = None
        self.attempts: List[Dict[str, Any]] = []
        self.origins = ["agent", "harness"]
        self.imports: List[str] = []
        self.save()

    def save(self) -> None:
        self.saved = {"Default Window Settings": self.default, "Startup Window Settings": self.startup,
                      "Window Settings": json.loads(json.dumps(self.live))}

    def answer(self, out: str = "ok") -> probe.Answer:
        if not self.automation:
            return probe.Answer(False, "", "Not authorized to send Apple events to Terminal. (-1743)", 0.1, False, "agent")
        return probe.Answer(True, out, "", 0.1, False, "agent")

    def require(self) -> None:
        self.answer().text()

    def tab(self, profile: str, recorder: bool) -> str:
        tty = "/dev/ttys%03d" % (len(self.tabs) + 1)
        self.tabs[tty] = profile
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
        assert path is not None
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
            self.save()
            self.tab(name, False)

    def as_xml(self, path: Path) -> bool:
        return False

    def screen_locked(self) -> bool:
        return self.locked

    def builtin_map(self) -> Dict[str, str]:
        return dict(BUILTIN)

    def system(self) -> Dict[str, str]:
        return {"macos": "27.3", "build": "x", "machine": "arm64", "terminal": "2.15 (489)"}

    def terminal_running(self) -> bool:
        return True

    def export(self, path: Path) -> Dict[str, Any]:
        return json.loads(json.dumps(self.saved))

    def replace(self, settings: Dict[str, Any], path: Path) -> None:
        self.replaced += 1
        self.saved = json.loads(json.dumps(settings))

    def inventory(self) -> probe.Inventory:
        self.require()
        return probe.Inventory(self.default, self.startup, list(self.live), dict(self.tabs))

    def new_window(self, command: str, profile: Optional[str]) -> str:
        self.require()
        return self.tab(profile or self.default, "record" in command)

    def run_in_tab(self, tty: str, command: str) -> probe.Answer:
        if self.automation and "record" in command:
            self.record(tty)
        return self.answer()

    def switch(self, tty: str, profile: str) -> probe.Answer:
        if self.automation:
            self.tabs[tty] = profile
        return self.answer(profile)

    def select(self, default: str, startup: str) -> probe.Answer:
        if self.automation:
            self.default, self.startup = default, startup
            self.save_selection()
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

    def close(self, tty: str) -> probe.Answer:
        if self.automation:
            self.tabs.pop(tty, None)
        return self.answer()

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
    def run_in(self, directory: str, base: str, automation: bool = True, set_default: bool = True,
               outside_edit: bool = False, refuse_from: Optional[int] = None, locked: bool = False) -> tuple:
        out = Path(directory) / "out"
        world = FakeTerminal(out / "session", automation, writes_back=outside_edit)
        world.refuse_from = refuse_from
        world.locked = locked
        if outside_edit:
            world.saved["Window Settings"]["Pro"]["keyMapBoundKeys"] = {"$000D": "\x1b\r"}
        session = probe.Session(out / "session", world, world)
        options = probe.Options(out=out, base=base, set_default=set_default)
        with mock.patch.object(probe, "time", Clock()):
            results = probe.ReloadExperiment(options, world, session, world, world, world, log=io.StringIO()).run()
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
            self.assertTrue(results["undo"]["profiles_restored"])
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
                          "that took the Shift+Return mapping out of `Pro`; saved profiles as before", rows[2])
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
            self.assertEqual(results["undo"], {"nothing_started": True})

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


class TableTest(unittest.TestCase):
    def test_runs_are_listed_by_system_version_and_say_what_was_seen(self) -> None:
        def result(macos: str, **routes: Any) -> Dict[str, Any]:
            return {"system": {"macos": macos, "machine": "arm64"}, "routes": routes,
                    "automation": [{"origin": "agent", "ok": False, "timed_out": True, "seconds": 40.0, "err": "no answer"},
                                   {"origin": "harness", "ok": True, "timed_out": False, "seconds": 0.42, "err": ""}],
                    "undo": {"delete": {"Basic 1": "Terminal got an error: can't delete (-10000)"}, "left_in_preferences": ["Basic 1"],
                             "differences": {}, "profiles_restored": False, "edited_preferences": True,
                             "after_restart": {"profiles_restored": True}}}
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


if __name__ == "__main__":
    unittest.main()
