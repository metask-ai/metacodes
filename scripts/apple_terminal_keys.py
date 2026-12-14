#!/usr/bin/env python3
from __future__ import annotations

import argparse
import collections
import contextlib
import copy
import hashlib
import json
import os
import platform
import plistlib
import re
import secrets
import select
import shlex
import signal
import subprocess
import sys
import time
import traceback
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Dict, Iterator, List, Optional, Sequence, Tuple

TERMINAL_APP = Path("/System/Applications/Utilities/Terminal.app")
DOMAIN = "com.apple.Terminal"
SHIFT_RETURN = "$000D"
NEWLINE_SEQUENCE = "\x1b\r"
PROFILE_PREFIX = "metacodes-key-probe-"
DEFAULT_KEY = "Default Window Settings"
STARTUP_KEY = "Startup Window Settings"
PROFILES_KEY = "Window Settings"
KEY_MAP = "keyMapBoundKeys"
LOOK_IGNORED = frozenset({"name", KEY_MAP})
VISIBLE_COLORS = ("background color", "normal text color", "bold text color", "cursor color")
VISIBLE_TEXTS = ("font name", "font size")
STANDARD_WINDOW = "AXStandardWindow"
DIALOG_PROCESSES = ("Terminal", "UserNotificationCenter", "CoreServicesUIAgent", "SecurityAgent")
ROUTES = ("import", "switch", "reimport")
ABORTED_WAIT = 5.0
ROUTE_TITLES = {
    "import": "1. `open` an exported profile with the mapping",
    "switch": "2. then switch the tab to it by AppleScript, make it default and startup",
    "reimport": "3. `defaults import`, then point the tab at the same profile by AppleScript",
}


class ProbeError(Exception):
    pass


class KeysRefused(ProbeError):
    pass


class Interrupted(BaseException):
    pass


STOP_SIGNALS = (signal.SIGINT, signal.SIGTERM)
SHARED_WINDOW = "left open: it is a tab of a window with tabs this run did not open"


def raise_interrupted(number: int, frame: Any) -> None:
    raise Interrupted("stopped by %s" % signal.Signals(number).name)


@contextlib.contextmanager
def handling(handler: Any) -> Iterator[None]:
    saved = {}
    try:
        for number in STOP_SIGNALS:
            saved[number] = signal.signal(number, handler)
    except ValueError:
        pass
    try:
        yield
    finally:
        for number, previous in saved.items():
            signal.signal(number, previous)


def interruptible() -> Any:
    return handling(raise_interrupted)


def shielded() -> Any:
    return handling(signal.SIG_IGN)


@dataclass(frozen=True)
class Key:
    code: int
    modifiers: Tuple[str, ...]
    label: str


KEYS: Dict[str, Key] = {
    "shift-return": Key(36, ("shift",), "Shift+Return"),
    "return": Key(36, (), "Return"),
    "f5": Key(96, (), "F5"),
    "shift-right": Key(124, ("shift",), "Shift+Right"),
    "option-left": Key(123, ("option",), "Option+Left"),
}
OTHER_KEYS = ("return", "f5", "shift-right", "option-left")


def with_shift_return(profile: Dict[str, Any], builtin_map: Dict[str, str]) -> Dict[str, Any]:
    changed = copy.deepcopy(profile)
    key_map = changed.get(KEY_MAP)
    if key_map is None:
        key_map = dict(builtin_map)
    if not isinstance(key_map, dict):
        raise ProbeError("the profile's %s is not a dictionary" % KEY_MAP)
    current = key_map.get(SHIFT_RETURN)
    if current not in (None, NEWLINE_SEQUENCE):
        raise ProbeError("Shift+Return already sends %r in this profile" % current)
    key_map[SHIFT_RETURN] = NEWLINE_SEQUENCE
    changed[KEY_MAP] = key_map
    return changed


def without_shift_return(profile: Dict[str, Any], builtin_map: Dict[str, str]) -> Dict[str, Any]:
    changed = copy.deepcopy(profile)
    key_map = changed.get(KEY_MAP)
    if not isinstance(key_map, dict) or SHIFT_RETURN not in key_map:
        return changed
    del key_map[SHIFT_RETURN]
    if key_map == builtin_map:
        del changed[KEY_MAP]
    return changed


def maps_shift_return(profile: Optional[Dict[str, Any]]) -> bool:
    key_map = (profile or {}).get(KEY_MAP)
    return isinstance(key_map, dict) and key_map.get(SHIFT_RETURN) == NEWLINE_SEQUENCE


def renamed(profile: Dict[str, Any], name: str) -> Dict[str, Any]:
    changed = copy.deepcopy(profile)
    changed["name"] = name
    changed.setdefault("type", PROFILES_KEY)
    return changed


def archive_objects(value: Any) -> Any:
    if not isinstance(value, bytes):
        return value
    try:
        archive = plistlib.loads(value)
    except Exception:
        return value
    if isinstance(archive, dict) and "$objects" in archive:
        return archive["$objects"]
    return value


def differing_keys(source: Dict[str, Any], other: Dict[str, Any]) -> List[str]:
    missing = object()
    return [name for name in sorted(set(source) | set(other))
            if archive_objects(source.get(name, missing)) != archive_objects(other.get(name, missing))]


def stored_differences(source: Dict[str, Any], other: Dict[str, Any]) -> List[str]:
    return [name for name in differing_keys(source, other) if name not in LOOK_IGNORED]


def is_look_key(name: str) -> bool:
    lowered = name.lower()
    return "color" in lowered or "font" in lowered


def preference_differences(before: Dict[str, Any], after: Dict[str, Any]) -> Dict[str, List[str]]:
    old = before.get(PROFILES_KEY) or {}
    new = after.get(PROFILES_KEY) or {}
    return {
        "added_profiles": sorted(set(new) - set(old)),
        "removed_profiles": sorted(set(old) - set(new)),
        "changed_profiles": sorted(name for name in set(old) & set(new) if differing_keys(old[name], new[name])),
        "changed_selection": [key for key in (DEFAULT_KEY, STARTUP_KEY) if before.get(key) != after.get(key)],
        "other_keys": sorted(key for key in (set(before) | set(after)) - {PROFILES_KEY, DEFAULT_KEY, STARTUP_KEY}
                             if before.get(key) != after.get(key)),
    }


def from_this_run(name: str, imports: Sequence[str]) -> bool:
    if name.startswith(PROFILE_PREFIX):
        return True
    return any(name == original or re.fullmatch(re.escape(original) + r"( \d+)+", name) for original in imports)


def mapped_profiles(settings: Dict[str, Any]) -> List[str]:
    return sorted(name for name, profile in (settings.get(PROFILES_KEY) or {}).items() if maps_shift_return(profile))


def profiles_restored(differences: Dict[str, List[str]]) -> bool:
    return not any(differences[key] for key in ("added_profiles", "removed_profiles", "changed_profiles", "changed_selection"))


def added_names(before: Sequence[str], after: Sequence[str]) -> List[str]:
    extra = collections.Counter(after) - collections.Counter(before)
    return [name for name in dict.fromkeys(after) for _ in range(extra[name])]


def spaced_hex(data: str) -> str:
    return " ".join(data[at:at + 2] for at in range(0, len(data), 2))


def applescript_text(value: str) -> str:
    if value.isascii() and value.isprintable():
        return '"%s"' % value.replace("\\", "\\\\").replace('"', '\\"')
    return "(character id {%s} as text)" % ", ".join(str(ord(char)) for char in value)


def script(*lines: str) -> str:
    return "\n".join(lines) + "\n"


def tab_script(tty: str, *action: str) -> str:
    return script(
        'tell application "Terminal"',
        "\tset wid to missing value",
        "\trepeat with w in windows",
        "\t\ttry",
        "\t\t\trepeat with i from 1 to (count of tabs of w)",
        "\t\t\t\tif (tty of tab i of w) is %s then" % applescript_text(tty),
        "\t\t\t\t\tset wid to id of w",
        "\t\t\t\t\tset ti to i",
        "\t\t\t\tend if",
        "\t\t\tend repeat",
        "\t\tend try",
        "\tend repeat",
        '\tif wid is missing value then error "no tab on " & %s' % applescript_text(tty),
        "\tset target to tab ti of window id wid",
        *("\t" + line for line in action),
        "end tell",
    )


def inventory_script() -> str:
    return script(
        "set sep to character id 9",
        "set out to {}",
        'tell application "Terminal"',
        '\tset end of out to "default" & sep & (name of default settings)',
        '\tset end of out to "startup" & sep & (name of startup settings)',
        "\trepeat with s in settings sets",
        '\t\tset end of out to "profile" & sep & (name of s)',
        "\tend repeat",
        "\trepeat with w in windows",
        "\t\ttry",
        "\t\t\tset wid to id of w",
        "\t\t\trepeat with i from 1 to (count of tabs of w)",
        "\t\t\t\ttry",
        '\t\t\t\t\tset end of out to "tab" & sep & wid & sep & (tty of tab i of w) & sep & (name of current settings of tab i of w)',
        "\t\t\t\tend try",
        "\t\t\tend repeat",
        "\t\tend try",
        "\tend repeat",
        "end tell",
        "set AppleScript's text item delimiters to character id 10",
        "return out as text",
    )


def look_lines(subject: str) -> List[str]:
    lines = ['set AppleScript\'s text item delimiters to ","']
    for name in VISIBLE_COLORS:
        lines += ["try", '\tset end of out to "%s" & sep & ((%s of %s) as text)' % (name, name, subject), "end try"]
    for name in VISIBLE_TEXTS:
        lines += ["try", '\tset end of out to "%s" & sep & (%s of %s)' % (name, name, subject), "end try"]
    return lines


def profile_look_script(profile: str) -> str:
    return script(
        "set sep to character id 9",
        "set out to {}",
        'tell application "Terminal"',
        "\tset subject to settings set %s" % applescript_text(profile),
        *("\t" + line for line in look_lines("subject")),
        "end tell",
        "set AppleScript's text item delimiters to character id 10",
        "return out as text",
    )


def tab_look_script(tty: str) -> str:
    return "set sep to character id 9\nset out to {}\n" + tab_script(tty, *look_lines("target")) + script(
        "set AppleScript's text item delimiters to character id 10",
        "return out as text",
    )


def new_window_script(command: str, profile: Optional[str]) -> str:
    switch = ["\tset current settings of target to settings set %s" % applescript_text(profile)] if profile else []
    return script(
        'tell application "Terminal"',
        "\tset target to do script %s" % applescript_text(command),
        *switch,
        "\treturn tty of target",
        "end tell",
    )


def selection_script(default: str, startup: str) -> str:
    return script(
        'tell application "Terminal"',
        "\tset default settings to settings set %s" % applescript_text(default),
        "\tset startup settings to settings set %s" % applescript_text(startup),
        "\treturn (name of default settings) & character id 9 & (name of startup settings)",
        "end tell",
    )


def delete_script(profile: str) -> str:
    return script(
        'tell application "Terminal"',
        "\tdelete settings set %s" % applescript_text(profile),
        '\treturn "ok"',
        "end tell",
    )


def window_title(slot: int) -> str:
    return "metacodes key probe [%d]" % slot


def key_script(key: Key, slot: int) -> str:
    using = " using {%s}" % ", ".join("%s down" % name for name in key.modifiers) if key.modifiers else ""
    return script(
        'tell application "System Events"',
        '\ttell process "Terminal"',
        "\t\tset frontmost to true",
        "\t\ttry",
        '\t\t\tperform action "AXRaise" of (first window whose name contains %s)' % applescript_text(window_title(slot)),
        "\t\tend try",
        "\tend tell",
        "\tdelay 0.3",
        "\tset frontName to name of first application process whose frontmost is true",
        '\tif frontName is not "Terminal" then error "refused: the frontmost application is " & frontName & ", not Terminal"',
        "\ttry",
        '\t\tset shown to name of (value of attribute "AXFocusedWindow" of process "Terminal")',
        "\ton error",
        '\t\tset shown to name of (first window of process "Terminal" whose value of attribute "AXMain" is true)',
        "\tend try",
        '\tif shown does not contain %s then error "refused: the front Terminal window is \\"" & shown & "\\", not the probe window"'
        % applescript_text(window_title(slot)),
        "\tkey code %d%s" % (key.code, using),
        "end tell",
    )


QUIT_SCRIPT = script('tell application "Terminal" to quit')


def close_script(tty: str, owned: Sequence[str]) -> str:
    return tab_script(
        tty,
        "set mine to {%s}" % ", ".join(applescript_text(other) for other in owned),
        "repeat with i from 1 to (count of tabs of window id wid)",
        '\tset there to ""',
        "\ttry",
        "\t\tset there to tty of tab i of window id wid",
        "\tend try",
        '\tif mine does not contain there then return "shared"',
        "end repeat",
        "close window id wid",
        'return "closed"',
    )


def dialogs_script() -> str:
    return script(
        "set sep to character id 9",
        "set out to {}",
        'tell application "System Events"',
        "\trepeat with p in {%s}" % ", ".join(applescript_text(name) for name in DIALOG_PROCESSES),
        "\t\tset pname to p as text",
        "\t\tif exists process pname then",
        "\t\t\trepeat with w in windows of process pname",
        '\t\t\t\tset shownTitle to ""',
        "\t\t\t\ttry",
        "\t\t\t\t\tset shownTitle to (name of w) as text",
        "\t\t\t\tend try",
        "\t\t\t\ttry",
        "\t\t\t\t\tset end of out to pname & sep & ((subrole of w) as text) & sep & (count of sheets of w) & sep & shownTitle",
        "\t\t\t\tend try",
        "\t\t\tend repeat",
        "\t\tend if",
        "\tend repeat",
        "end tell",
        "set AppleScript's text item delimiters to character id 10",
        "return out as text",
    )


@dataclass
class Inventory:
    default: str = ""
    startup: str = ""
    profiles: List[str] = field(default_factory=list)
    tabs: Dict[str, str] = field(default_factory=dict)
    windows: Dict[str, str] = field(default_factory=dict)

    def shares_window(self, tty: str, owned: Sequence[str]) -> bool:
        return any(window == self.windows.get(tty) and other not in owned for other, window in self.windows.items())


def parse_inventory(text: str) -> Inventory:
    found = Inventory()
    for line in text.splitlines():
        parts = line.split("\t")
        if parts[0] == "default" and len(parts) == 2:
            found.default = parts[1]
        elif parts[0] == "startup" and len(parts) == 2:
            found.startup = parts[1]
        elif parts[0] == "profile" and len(parts) == 2:
            found.profiles.append(parts[1])
        elif parts[0] == "tab" and len(parts) == 4:
            found.tabs[parts[2]] = parts[3]
            found.windows[parts[2]] = parts[1]
    return found


def parse_look(text: str) -> Dict[str, str]:
    return dict(line.split("\t", 1) for line in text.splitlines() if "\t" in line)


def parse_dialogs(text: str) -> List[str]:
    found = []
    for line in text.splitlines():
        parts = line.split("\t")
        if len(parts) != 4:
            continue
        process, subrole, sheets, title = parts
        if process != "Terminal" or subrole != STANDARD_WINDOW or sheets != "0":
            found.append("%s: %s%s" % (process, title or subrole, " (sheet)" if sheets != "0" else ""))
    return found


def write_json(path: Path, value: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    partial = path.with_name(path.name + ".partial")
    partial.write_text(json.dumps(value, indent=1, sort_keys=True) + "\n", encoding="utf-8")
    os.replace(partial, path)


def read_json(path: Path) -> Any:
    return json.loads(path.read_text(encoding="utf-8"))


def claim_slot(session: Path) -> Tuple[int, Path]:
    number = 1
    while True:
        slot = session / ("slot-%d" % number)
        try:
            slot.mkdir(parents=True)
            return number, slot
        except FileExistsError:
            number += 1


def recorders_stopped(session: Path) -> bool:
    return (session / "stop").exists() or (session / "stop-recorders").exists()


def record(session: Path, max_seconds: float) -> int:
    import termios
    import tty

    number, slot = claim_slot(session)
    descriptor = sys.stdin.fileno()
    device = os.ttyname(descriptor)
    saved = termios.tcgetattr(descriptor)
    log = slot / "keys.jsonl"
    log.touch()
    sys.stdout.write("\x1b]2;%s\x07" % window_title(number))
    sys.stdout.write("%s on %s: keys pressed here are recorded, Ctrl+D ends it.\r\n" % (window_title(number), device))
    sys.stdout.flush()
    deadline = time.time() + max_seconds
    try:
        tty.setraw(descriptor)
        write_json(slot / "ready.json", {"slot": number, "tty": device, "pid": os.getpid()})
        with log.open("a", encoding="utf-8") as out:
            while time.time() < deadline and not recorders_stopped(session) and not (slot / "stop").exists():
                readable, _, _ = select.select([descriptor], [], [], 0.1)
                if not readable:
                    continue
                data = os.read(descriptor, 256)
                if not data or data == b"\x04":
                    break
                out.write(json.dumps({"at": time.time(), "hex": data.hex()}) + "\n")
                out.flush()
    finally:
        termios.tcsetattr(descriptor, termios.TCSADRAIN, saved)
        write_json(slot / "done.json", {"at": time.time()})
    return 0


def run_script_file(osascript: str, path: Path, timeout: float) -> Dict[str, Any]:
    started = time.time()
    try:
        done = subprocess.run([osascript, str(path)], capture_output=True, text=True, timeout=timeout, stdin=subprocess.DEVNULL)
    except subprocess.TimeoutExpired:
        return {"ok": False, "out": "", "err": "no answer in %d s" % timeout, "seconds": round(time.time() - started, 2), "timed_out": True}
    except OSError as error:
        return {"ok": False, "out": "", "err": str(error), "seconds": round(time.time() - started, 2), "timed_out": False}
    return {"ok": done.returncode == 0, "out": done.stdout.rstrip("\n"), "err": done.stderr.strip(),
            "seconds": round(time.time() - started, 2), "timed_out": False}


def serve(session: Path, osascript: str, max_seconds: float) -> int:
    requests = session / "requests"
    answers = session / "answers"
    requests.mkdir(parents=True, exist_ok=True)
    answers.mkdir(parents=True, exist_ok=True)
    try:
        device: Optional[str] = os.ttyname(sys.stdin.fileno())
    except (OSError, ValueError, AttributeError):
        device = None
    write_json(session / "agent.json", {"tty": device, "pid": os.getpid()})
    deadline = time.time() + max_seconds
    while time.time() < deadline and not (session / "stop").exists():
        for request in sorted(requests.glob("*.json")):
            answer = answers / request.name
            if answer.exists():
                continue
            wanted = read_json(request)
            write_json(answer, run_script_file(osascript, Path(wanted["script"]), wanted["timeout"]))
        time.sleep(0.05)
    closing = session / "close.applescript"
    if closing.exists():
        subprocess.Popen(["/bin/sh", "-c", "sleep 1; exec %s %s" % (shlex.quote(osascript), shlex.quote(str(closing)))],
                         stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    return 0


@dataclass
class Answer:
    ok: bool
    out: str
    err: str
    seconds: float
    timed_out: bool
    origin: str

    def text(self) -> str:
        if self.ok:
            return self.out
        raise ProbeError("Terminal did not run the AppleScript (%s): %s" % (self.origin, self.err or "no output"))


@dataclass
class Tools:
    osascript: str = "/usr/bin/osascript"
    opener: str = "/usr/bin/open"
    defaults: str = "/usr/bin/defaults"
    screencapture: str = "/usr/sbin/screencapture"
    pgrep: str = "/usr/bin/pgrep"
    plutil: str = "/usr/bin/plutil"
    python: str = sys.executable
    terminal: Path = TERMINAL_APP

    def open_in_terminal(self, path: Optional[Path]) -> None:
        argv = [self.opener, "-a", str(self.terminal)] + ([str(path)] if path else [])
        done = subprocess.run(argv, capture_output=True, text=True)
        if done.returncode != 0:
            raise ProbeError("%s failed: %s" % (" ".join(argv), done.stderr.strip()))

    def terminal_running(self) -> bool:
        return subprocess.run([self.pgrep, "-x", "Terminal"], capture_output=True).returncode == 0

    def screen_locked(self) -> bool:
        done = subprocess.run(["/usr/sbin/ioreg", "-n", "Root", "-d1", "-a"], capture_output=True)
        try:
            root = plistlib.loads(done.stdout)
        except Exception:
            return False
        users = root.get("IOConsoleUsers") or []
        return bool(root.get("IOConsoleLocked")) or any(user.get("CGSSessionScreenIsLocked") for user in users)

    def quit_terminal(self, path: Path) -> Dict[str, Any]:
        return run_script_file(self.osascript, path, 20.0)

    def as_xml(self, path: Path) -> bool:
        return subprocess.run([self.plutil, "-convert", "xml1", str(path)], capture_output=True).returncode == 0

    def builtin_map(self) -> Dict[str, str]:
        path = self.terminal / "Contents" / "Resources" / "keyMappings.plist"
        done = subprocess.run([self.plutil, "-convert", "binary1", "-o", "-", str(path)], capture_output=True)
        if done.returncode != 0:
            raise ProbeError("plutil could not read %s: %s" % (path, done.stderr.decode("utf-8", "replace").strip()))
        return plistlib.loads(done.stdout)

    def system(self) -> Dict[str, str]:
        def said(flag: str) -> str:
            return subprocess.run(["/usr/bin/sw_vers", flag], capture_output=True, text=True).stdout.strip()
        with (self.terminal / "Contents" / "Info.plist").open("rb") as handle:
            info = plistlib.load(handle)
        return {"macos": said("-productVersion"), "build": said("-buildVersion"), "machine": platform.machine(),
                "terminal": "%s (%s)" % (info.get("CFBundleShortVersionString", "?"), info.get("CFBundleVersion", "?"))}


class Preferences:
    def __init__(self, tools: Tools, domain: str = DOMAIN) -> None:
        self.tools = tools
        self.domain = domain

    def export(self, path: Path) -> Dict[str, Any]:
        path.parent.mkdir(parents=True, exist_ok=True)
        done = subprocess.run([self.tools.defaults, "export", self.domain, str(path)], capture_output=True, text=True)
        if done.returncode != 0:
            raise ProbeError("defaults export %s failed: %s" % (self.domain, done.stderr.strip()))
        with path.open("rb") as handle:
            return plistlib.load(handle)

    def replace(self, settings: Dict[str, Any], path: Path) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("wb") as handle:
            plistlib.dump(settings, handle, fmt=plistlib.FMT_BINARY)
        done = subprocess.run([self.tools.defaults, "import", self.domain, str(path)], capture_output=True, text=True)
        if done.returncode != 0:
            raise ProbeError("defaults import %s failed: %s" % (self.domain, done.stderr.strip()))


class Scripts:
    def __init__(self, session: Path, tools: Tools, origins: Sequence[str], first_timeout: float = 30.0,
                 timeout: float = 20.0, grace: float = 10.0) -> None:
        self.session = session
        self.tools = tools
        self.origins = list(origins)
        self.first_timeout = first_timeout
        self.timeout = timeout
        self.grace = grace
        self.chosen: Optional[str] = None
        self.aborting = False
        self.attempts: List[Dict[str, Any]] = []
        self.count = 0

    def send(self, origin: str, name: str, source: str, timeout: float) -> Answer:
        self.count += 1
        stem = "%03d-%s-%s" % (self.count, origin, name)
        path = self.session / "scripts" / (stem + ".applescript")
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(source, encoding="ascii")
        if origin == "agent":
            raw = self.through_agent(stem, path, timeout)
        else:
            raw = run_script_file(self.tools.osascript, path, timeout)
        write_json(path.with_suffix(".json"), raw)
        return Answer(origin=origin, **raw)

    def through_agent(self, stem: str, path: Path, timeout: float) -> Dict[str, Any]:
        request = self.session / "requests" / (stem + ".json")
        write_json(request, {"script": str(path), "timeout": timeout})
        answer = self.session / "answers" / request.name
        waited = timeout + self.grace
        if self.aborting:
            waited = min(waited, ABORTED_WAIT)
        deadline = time.time() + waited
        while time.time() < deadline:
            if answer.exists():
                return read_json(answer)
            time.sleep(0.05)
        return {"ok": False, "out": "", "err": "the window that sends AppleScript did not answer in %d s" % waited,
                "seconds": waited, "timed_out": True}

    def abort(self) -> None:
        self.aborting = True

    def ask(self, name: str, source: str) -> Answer:
        if self.chosen is not None:
            answer = self.send(self.chosen, name, source, self.timeout)
            if answer.ok or not (self.aborting and answer.timed_out):
                return answer
            self.origins.remove(self.chosen)
            self.chosen = None
        last: Optional[Answer] = None
        for origin in list(self.origins):
            last = self.send(origin, name, source, self.first_timeout)
            self.attempts.append({"origin": origin, "script": name, "ok": last.ok, "err": last.err,
                                  "seconds": last.seconds, "timed_out": last.timed_out})
            if last.ok:
                self.chosen = origin
                return last
            self.origins.remove(origin)
        if last is None:
            return Answer(False, "", "no way left to send AppleScript to Terminal", 0.0, False, "none")
        return last


class TerminalControl:
    def __init__(self, scripts: Scripts) -> None:
        self.scripts = scripts

    def inventory(self) -> Inventory:
        return parse_inventory(self.scripts.ask("inventory", inventory_script()).text())

    def new_window(self, command: str, profile: Optional[str]) -> str:
        return self.scripts.ask("new-window", new_window_script(command, profile)).text().strip()

    def run_in_tab(self, tty: str, command: str) -> Answer:
        return self.scripts.ask("run-in-tab", tab_script(tty, "do script %s in target" % applescript_text(command), 'return "ok"'))

    def switch(self, tty: str, profile: str) -> Answer:
        return self.scripts.ask("switch", tab_script(
            tty, "set current settings of target to settings set %s" % applescript_text(profile),
            "return name of current settings of target"))

    def select(self, default: str, startup: str) -> Answer:
        return self.scripts.ask("select", selection_script(default, startup))

    def delete(self, profile: str) -> Answer:
        return self.scripts.ask("delete", delete_script(profile))

    def profile_look(self, profile: str) -> Dict[str, str]:
        return parse_look(self.scripts.ask("profile-look", profile_look_script(profile)).text())

    def tab_look(self, tty: str) -> Dict[str, str]:
        return parse_look(self.scripts.ask("tab-look", tab_look_script(tty)).text())

    def focus(self, tty: str, title: str) -> Answer:
        return self.scripts.ask("focus", tab_script(
            tty, "activate", "try", "\tset custom title of target to %s" % applescript_text(title),
            "\tset title displays custom title of target to true", "end try",
            "try", "\tset selected of target to true", "end try",
            "try", "\tset index of window id wid to 1", "end try",
            "try", "\tset frontmost of window id wid to true", "end try", 'return "ok"'))

    def close(self, tty: str, owned: Sequence[str]) -> Answer:
        return self.scripts.ask("close", close_script(tty, owned))


class SystemEventsKeys:
    name = "system-events"
    wait = 3.0

    def __init__(self, session: Path, tools: Tools) -> None:
        self.session = session
        self.tools = tools
        self.count = 0

    def run(self, name: str, source: str, timeout: float = 20.0) -> Dict[str, Any]:
        self.count += 1
        path = self.session / "scripts" / ("keys-%03d-%s.applescript" % (self.count, name))
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(source, encoding="ascii")
        done = run_script_file(self.tools.osascript, path, timeout)
        write_json(path.with_suffix(".json"), done)
        return done

    def press(self, key: Key, slot: "Slot") -> str:
        done = self.run("press", key_script(key, slot.number), 30.0)
        return "" if done["ok"] else done["err"] or "osascript failed"

    def dialogs(self) -> Optional[List[str]]:
        done = self.run("dialogs", dialogs_script())
        return parse_dialogs(done["out"]) if done["ok"] else None


class ManualKeys:
    name = "manual"
    wait = 90.0

    def press(self, key: Key, slot: "Slot") -> str:
        sys.stderr.write("\n>>> Press %s in the Terminal window titled \"%s\" (%s). Waiting %d s.\n"
                         % (key.label, window_title(slot.number), slot.tty, self.wait))
        sys.stderr.flush()
        return ""

    def dialogs(self) -> Optional[List[str]]:
        return None


@dataclass
class Slot:
    number: int
    path: Path
    tty: str

    def lines(self) -> List[str]:
        log = self.path / "keys.jsonl"
        if not log.exists():
            return []
        return [line for line in log.read_text(encoding="utf-8").splitlines() if line.endswith("}")]

    def since(self, mark: int) -> str:
        return "".join(json.loads(line)["hex"] for line in self.lines()[mark:])


@dataclass
class Observation:
    key: str
    hex: str
    elsewhere: Dict[str, str] = field(default_factory=dict)
    error: str = ""


class Session:
    def __init__(self, directory: Path, tools: Tools, keys: Any) -> None:
        self.directory = directory
        self.tools = tools
        self.keys = keys
        self.slots: Dict[int, Slot] = {}
        self.strays: List[str] = []
        directory.mkdir(parents=True, exist_ok=True)

    def agent_tty(self) -> Optional[str]:
        ready = self.directory / "agent.json"
        return read_json(ready).get("tty") if ready.exists() else None

    def owned(self) -> List[str]:
        agent = self.agent_tty()
        return [slot.tty for slot in self.slots.values()] + self.strays + ([agent] if agent else [])

    def start_agent(self, scripts: Any) -> bool:
        if "agent" not in scripts.origins:
            return False
        ready = self.directory / "agent.json"
        argv = [self.tools.python, str(Path(__file__).resolve()), "agent", "--session", str(self.directory)]
        self.tools.open_in_terminal(self.command_file("agent", argv))
        deadline = time.time() + 30
        while time.time() < deadline and not ready.exists():
            time.sleep(0.1)
        if not ready.exists():
            scripts.origins.remove("agent")
        return ready.exists()

    def close_owned(self, control: Any, ttys: Sequence[str]) -> Dict[str, str]:
        owned = self.owned()
        agent = self.agent_tty()
        try:
            seen = control.inventory()
        except ProbeError as error:
            return {tty: str(error) for tty in ttys}
        closed: Dict[str, str] = {}
        gone: List[str] = []
        for tty in ttys:
            window = seen.windows.get(tty)
            if window is None:
                closed[tty] = "already closed"
            elif window in gone:
                closed[tty] = "closed"
            elif seen.shares_window(tty, owned):
                closed[tty] = SHARED_WINDOW
            elif agent is not None and tty != agent and seen.windows.get(agent) == window:
                closed[tty] = "closes with the helper window"
            else:
                answer = control.close(tty, owned)
                if not answer.ok:
                    closed[tty] = answer.err
                elif answer.out != "closed":
                    closed[tty] = SHARED_WINDOW
                else:
                    closed[tty] = "closed"
                    gone.append(window)
        return closed

    def stop_agent(self, control: Any, final: Optional[str] = None) -> str:
        agent = self.agent_tty()
        said = "no helper window"
        if agent is not None:
            owned = self.owned()
            said = "closes itself"
            try:
                if control.inventory().shares_window(agent, owned):
                    said = SHARED_WINDOW
            except ProbeError as error:
                said = "not checked: %s" % error
            (self.directory / "close.applescript").write_text(final or close_script(agent, owned), encoding="ascii")
        (self.directory / "stop").touch()
        return said

    def recorder_argv(self) -> List[str]:
        return [self.tools.python, str(Path(__file__).resolve()), "record", "--session", str(self.directory)]

    def recorder_command(self) -> str:
        return "exec " + " ".join(shlex.quote(word) for word in self.recorder_argv())

    def command_file(self, name: str, argv: Sequence[str]) -> Path:
        path = self.directory / (name + ".command")
        path.write_text("#!/bin/sh\nexec %s\n" % " ".join(shlex.quote(word) for word in argv), encoding="utf-8")
        path.chmod(0o755)
        return path

    def new_slot(self, timeout: float = 60.0) -> Slot:
        deadline = time.time() + timeout
        while time.time() < deadline:
            for ready in sorted(self.directory.glob("slot-*/ready.json")):
                facts = read_json(ready)
                if facts["slot"] not in self.slots:
                    slot = Slot(facts["slot"], ready.parent, facts["tty"])
                    self.slots[slot.number] = slot
                    return slot
            time.sleep(0.1)
        raise ProbeError("no probe started in a Terminal window within %d s" % timeout)

    def command_window(self) -> Slot:
        self.tools.open_in_terminal(self.command_file("record", self.recorder_argv()))
        return self.new_slot()

    def measure(self, slot: Slot, key_name: str, focus: Any = None) -> Observation:
        seen = Observation(key_name, "")
        for _ in range(2):
            marks = {number: len(other.lines()) for number, other in self.slots.items()}
            if focus is not None:
                focus(slot)
                time.sleep(0.4)
            seen.error = self.keys.press(KEYS[key_name], slot)
            deadline = time.time() + self.keys.wait
            while time.time() < deadline and not seen.hex:
                time.sleep(0.05)
                seen.hex = slot.since(marks[slot.number])
            if seen.hex:
                time.sleep(0.3)
                seen.hex = slot.since(marks[slot.number])
            for number, other in self.slots.items():
                stray = other.since(marks[number]) if number != slot.number else ""
                if stray:
                    seen.elsewhere["slot-%d" % number] = seen.elsewhere.get("slot-%d" % number, "") + stray
            if seen.hex or seen.error or not seen.elsewhere:
                break
        return seen

    def stop_recorders(self, timeout: float = 5.0) -> None:
        (self.directory / "stop-recorders").touch()
        deadline = time.time() + timeout
        while time.time() < deadline and not all((slot.path / "done.json").exists() for slot in self.slots.values()):
            time.sleep(0.1)


@dataclass
class Options:
    out: Path
    base: str = "temp"
    source_profile: Optional[str] = None
    set_default: bool = False
    restart_terminal: bool = False
    screenshots: bool = False
    other_keys: bool = True
    focus: bool = True


class ReloadExperiment:
    def __init__(self, options: Options, tools: Tools, session: Session, control: Any, preferences: Any, scripts: Any,
                 log: Any = None) -> None:
        self.options = options
        self.log = log if log is not None else sys.stderr
        self.tools = tools
        self.session = session
        self.control = control
        self.preferences = preferences
        self.scripts = scripts
        self.keys = session.keys
        self.builtin_map: Dict[str, str] = {}
        self.before: Dict[str, Any] = {}
        self.default_name = ""
        self.startup_name = ""
        self.base = ""
        self.base_profile: Dict[str, Any] = {}
        self.base_slot: Optional[Slot] = None
        self.imported: Optional[str] = None
        self.initial_profiles: List[str] = []
        self.created: List[str] = []
        self.imports: List[str] = []
        self.importing: Optional[str] = None
        self.tabs_before_import: List[str] = []
        self.restoring = False
        self.abandoned: List[str] = []
        self.selection_changed = False
        self.preferences_edited = False
        self.shots = 0
        self.results: Dict[str, Any] = {"schema": 1, "routes": {}, "events": [], "automation": scripts.attempts}

    def note(self, step: str, **details: Any) -> None:
        self.results["events"].append(dict(details, step=step, at=round(time.time(), 2)))
        self.log.write("[%s] %s\n" % (step, json.dumps(details, sort_keys=True, default=str)))
        self.log.flush()

    def save_state(self) -> None:
        write_json(self.options.out / "state.json", {
            "default": self.default_name, "startup": self.startup_name, "created": self.created, "base": self.options.base,
            "initial_profiles": self.initial_profiles, "importing": self.importing, "imports": self.imports,
            "selection_changed": self.selection_changed, "preferences_edited": self.preferences_edited,
            "owned_ttys": self.session.owned(),
        })

    def shot(self, name: str) -> None:
        if not self.options.screenshots:
            return
        self.shots += 1
        path = self.options.out / "screens" / ("%02d-%s.png" % (self.shots, name))
        path.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run([self.tools.screencapture, "-x", str(path)], capture_output=True)

    def export(self, name: str) -> Dict[str, Any]:
        return self.preferences.export(self.options.out / "preferences" / (name + ".plist"))

    def stored_profile(self, name: str, wanted: bool = True, mapped: Optional[bool] = None,
                       timeout: float = 5.0) -> Optional[Dict[str, Any]]:
        deadline = time.time() + timeout
        while True:
            profile = (self.export("poll").get(PROFILES_KEY) or {}).get(name)
            settled = (profile is not None) == wanted and (mapped is None or maps_shift_return(profile) == mapped)
            if settled or time.time() >= deadline:
                return profile
            time.sleep(0.5)

    def focus(self, slot: Slot) -> None:
        if self.options.focus:
            self.control.focus(slot.tty, window_title(slot.number))

    def look_differences(self, ours: Dict[str, str], theirs: Dict[str, str]) -> List[str]:
        return sorted(name for name in set(ours) | set(theirs) if ours.get(name) != theirs.get(name))

    def measure(self, slot: Slot, key_name: str = "shift-return") -> Optional[str]:
        seen = self.session.measure(slot, key_name, self.focus)
        self.note("key", key=key_name, slot=slot.number, tty=slot.tty, bytes=spaced_hex(seen.hex),
                  elsewhere=seen.elsewhere, error=seen.error)
        if seen.error:
            raise KeysRefused("%s was not pressed: %s" % (KEYS[key_name].label, seen.error))
        return seen.hex

    def scripted_window(self, profile: str) -> Slot:
        self.control.new_window(self.session.recorder_command(), profile)
        slot = self.session.new_slot()
        self.save_state()
        return slot

    def window_in(self, profile: str) -> Slot:
        if self.options.base == "default":
            slot = self.session.command_window()
            self.save_state()
            return slot
        return self.scripted_window(profile)

    def import_document(self, path: Path, known: Inventory) -> Tuple[Inventory, List[str], List[str]]:
        self.importing = path.stem
        self.imports += [path.stem] if path.stem not in self.imports else []
        self.tabs_before_import = list(known.tabs)
        self.save_state()
        self.tools.open_in_terminal(path)
        deadline = time.time() + 15
        seen = known
        while time.time() < deadline:
            time.sleep(0.5)
            seen = self.control.inventory()
            if set(seen.profiles) != set(known.profiles) or set(seen.tabs) != set(known.tabs):
                time.sleep(1.5)
                seen = self.control.inventory()
                break
        names = [name for name in added_names(known.profiles, seen.profiles) if self.ours(name)]
        ttys = [tty for tty in seen.tabs if tty not in known.tabs and seen.tabs[tty] in (names or [path.stem])]
        self.created += [name for name in names if name not in self.created and name not in self.initial_profiles]
        self.session.strays += ttys
        self.importing = None
        self.save_state()
        return seen, names, ttys

    def write_document(self, directory: str, profile: Dict[str, Any]) -> Path:
        path = self.options.out / directory / (profile["name"] + ".terminal")
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("wb") as handle:
            plistlib.dump(profile, handle, fmt=plistlib.FMT_BINARY)
        self.tools.as_xml(path)
        return path

    def start_agent(self) -> None:
        if "agent" in self.scripts.origins and not self.session.start_agent(self.scripts):
            self.note("agent", started=False)

    def saved_settings(self) -> Dict[str, Any]:
        settings = self.export("before")
        if settings.get(PROFILES_KEY) and settings.get(DEFAULT_KEY):
            return settings
        if not self.options.restart_terminal:
            raise ProbeError("Terminal has saved no profiles yet: open Terminal, quit it, and run this again")
        if not self.tools.terminal_running():
            self.tools.open_in_terminal(None)
            time.sleep(5.0)
        self.note("first-launch", quit=self.quit_terminal())
        settings = self.export("before")
        if not settings.get(PROFILES_KEY) or not settings.get(DEFAULT_KEY):
            raise ProbeError("Terminal saved no profiles after its first launch")
        return settings

    def prepare(self) -> None:
        self.results["system"] = self.tools.system()
        if self.tools.screen_locked():
            raise ProbeError("the screen is locked: keys cannot reach Terminal")
        self.results["options"] = {"base": self.options.base, "set_default": self.options.set_default,
                                   "restart_terminal": self.options.restart_terminal, "keys": self.keys.name}
        self.builtin_map = self.tools.builtin_map()
        self.before = self.saved_settings()
        self.default_name = self.before[DEFAULT_KEY]
        self.startup_name = self.before.get(STARTUP_KEY) or self.default_name
        self.save_state()
        self.start_agent()
        self.shot("start")
        known = self.control.inventory()
        self.initial_profiles = list(known.profiles)
        self.save_state()
        self.note("inventory", default=known.default, startup=known.startup, profiles=known.profiles, tabs=len(known.tabs))
        source_name = self.options.source_profile or self.default_name
        source = (self.before[PROFILES_KEY]).get(source_name)
        if source is None:
            raise ProbeError("no profile named %r in Terminal's saved settings" % source_name)
        if self.options.base == "default":
            if maps_shift_return(source):
                raise ProbeError("the default profile %r already maps Shift+Return: use --base temp" % source_name)
            self.base = self.default_name
            self.base_profile = source
            self.base_slot = self.session.command_window()
            self.save_state()
        else:
            self.base = PROFILE_PREFIX + secrets.token_hex(3)
            self.base_profile = renamed(without_shift_return(source, self.builtin_map), self.base)
            self.results["options"]["source_mapped_shift_return"] = maps_shift_return(source)
            _, names, ttys = self.import_document(self.write_document("base", self.base_profile), known)
            self.note("base-import", wanted=self.base, new_profiles=names, new_tabs=ttys)
            if names != [self.base]:
                raise ProbeError("importing the temporary profile %r gave %r" % (self.base, names))
            self.base_slot = self.scripted_window(self.base)
        self.results["base"] = {"profile": self.base, "source": source_name, "mode": self.options.base}
        if self.options.base == "temp":
            copied = self.stored_profile(self.base)
            self.results["base"]["in_preferences"] = copied is not None
            if copied is not None:
                self.results["base"]["stored_differences"] = stored_differences(self.base_profile, copied)
            self.results["base"]["visible_differences"] = self.look_differences(
                self.control.profile_look(source_name), self.control.profile_look(self.base))
        baseline = self.measure(self.base_slot)
        self.results["baseline"] = {"shift_return": baseline, "return": self.measure(self.base_slot, "return")}
        if not baseline:
            raise ProbeError("no bytes reached the probe window: the key presses are not arriving")

    def route_import(self) -> None:
        route: Dict[str, Any] = {}
        self.results["routes"]["import"] = route
        assert self.base_slot is not None
        stored = self.stored_profile(self.base)
        route["base_in_preferences"] = stored is not None
        mapped = with_shift_return(renamed(stored if stored is not None else self.base_profile, self.base), self.builtin_map)
        known = self.control.inventory()
        self.shot("before-import")
        seen, names, ttys = self.import_document(self.write_document("import", mapped), known)
        self.shot("after-import")
        route["new_profiles"] = names
        route["new_tabs"] = len(ttys)
        route["default_after"] = seen.default
        route["startup_after"] = seen.startup
        route["dialogs"] = self.keys.dialogs()
        if names:
            self.imported = names[0]
            route["imported_name"] = names[0]
        elif (ttys and seen.tabs[ttys[0]] == self.base) or maps_shift_return(self.stored_profile(self.base, mapped=True)):
            self.imported = self.base
            route["imported_name"] = None
            route["replaced_in_place"] = True
        self.note("import", **route)
        if ttys:
            route["new_window_profile"] = seen.tabs[ttys[0]]
            self.control.run_in_tab(ttys[0], self.session.recorder_command()).text()
            self.session.strays.remove(ttys[0])
            route["new_window"] = self.measure(self.session.new_slot())
            self.save_state()
        else:
            route["new_window"] = None
            route["new_window_note"] = "the import opened no window"
        route["current_tab"] = self.measure(self.base_slot)
        if names:
            route["visible_differences"] = self.look_differences(
                self.control.profile_look(self.base), self.control.profile_look(names[0]))
            copied = self.stored_profile(names[0])
            route["imported_in_preferences"] = copied is not None
            if copied is not None:
                route["stored_differences"] = stored_differences(mapped, copied)
            route["base_unchanged"] = self.stored_profile(self.base) == stored if stored is not None else None

    def route_switch(self) -> None:
        route: Dict[str, Any] = {}
        self.results["routes"]["switch"] = route
        assert self.base_slot is not None
        if self.imported is None:
            route["skipped"] = "nothing was imported"
            return
        look_before = self.control.tab_look(self.base_slot.tty)
        answer = self.control.switch(self.base_slot.tty, self.imported)
        route["switched_to"] = answer.out if answer.ok else None
        route["switch_error"] = "" if answer.ok else answer.err
        self.shot("after-switch")
        route["current_tab"] = self.measure(self.base_slot)
        look_after = self.control.tab_look(self.base_slot.tty)
        route["visible_differences"] = self.look_differences(look_before, look_after)
        if self.options.other_keys:
            route["other_keys"] = {name: self.measure(self.base_slot, name) for name in OTHER_KEYS}
        if not self.options.set_default:
            route["new_window"] = None
            route["new_window_note"] = "not run: making it the default profile needs --set-default"
            return
        self.selection_changed = True
        self.save_state()
        try:
            chosen = self.control.select(self.imported, self.imported)
            route["selected"] = chosen.out.split("\t") if chosen.ok else None
            route["select_error"] = "" if chosen.ok else chosen.err
            time.sleep(1.0)
            stored = self.export("selected")
            route["selection_in_preferences"] = [stored.get(DEFAULT_KEY), stored.get(STARTUP_KEY)]
            slot = self.session.command_window()
            route["new_window_profile"] = self.control.inventory().tabs.get(slot.tty)
            route["new_window"] = self.measure(slot)
        finally:
            restored = self.control.select(self.default_name, self.startup_name)
            route["selection_restored"] = restored.ok and restored.out.split("\t") == [self.default_name, self.startup_name]
            self.selection_changed = not route["selection_restored"]
            self.save_state()

    def route_reimport(self) -> None:
        route: Dict[str, Any] = {}
        self.results["routes"]["reimport"] = route
        if self.imported == self.base:
            route["skipped"] = "the import already replaced the profile in place"
            return
        slot = self.window_in(self.base)
        route["before"] = self.measure(slot)
        settings = self.export("reimport-before")
        stored = (settings.get(PROFILES_KEY) or {}).get(self.base)
        route["base_in_preferences"] = stored is not None
        settings.setdefault(PROFILES_KEY, {})[self.base] = with_shift_return(
            stored if stored is not None else self.base_profile, self.builtin_map)
        self.preferences_edited = True
        self.save_state()
        self.preferences.replace(settings, self.options.out / "preferences" / "reimport-edit.plist")
        route["mapping_in_preferences"] = maps_shift_return(self.stored_profile(self.base))
        route["after_defaults_import"] = self.measure(slot)
        look_before = self.control.tab_look(slot.tty)
        answer = self.control.switch(slot.tty, self.base)
        route["switched_to"] = answer.out if answer.ok else None
        route["switch_error"] = "" if answer.ok else answer.err
        route["current_tab"] = self.measure(slot)
        look_after = self.control.tab_look(slot.tty)
        route["visible_differences"] = self.look_differences(look_before, look_after)
        route["new_window"] = self.measure(self.window_in(self.base))
        route["mapping_survives"] = maps_shift_return(self.stored_profile(self.base))

    def close_windows(self) -> Dict[str, str]:
        for tty in self.session.strays:
            self.control.run_in_tab(tty, "exit")
        if self.session.strays:
            time.sleep(1.0)
        return self.session.close_owned(self.control, [slot.tty for slot in self.session.slots.values()] + self.session.strays)

    def ours(self, name: Any) -> bool:
        return isinstance(name, str) and from_this_run(name, self.imports)

    def ours_alone(self, name: Any) -> bool:
        return self.ours(name) and name not in (self.before.get(PROFILES_KEY) or {}) and name not in self.initial_profiles

    def restore_selection(self, undo: Dict[str, Any]) -> None:
        try:
            seen = self.control.inventory()
        except ProbeError as error:
            undo["selection_error"] = str(error)
            return
        default = self.default_name if self.ours_alone(seen.default) else seen.default
        startup = self.startup_name if self.ours_alone(seen.startup) else seen.startup
        if (default, startup) != (seen.default, seen.startup):
            restored = self.control.select(default, startup)
            undo["selection_restored"] = restored.ok
            self.selection_changed = not restored.ok
        else:
            self.selection_changed = False

    def claim_interrupted_import(self) -> None:
        if self.importing is None:
            return
        try:
            seen = self.control.inventory()
        except ProbeError:
            return
        added = [name for name in added_names(self.initial_profiles, seen.profiles) if self.ours_alone(name)]
        self.session.strays += [tty for tty, profile in seen.tabs.items()
                                if tty not in self.tabs_before_import and tty not in self.session.owned() and profile in added]

    def delete_added(self, undo: Dict[str, Any]) -> None:
        undo["delete"] = {}
        added = list(dict.fromkeys(self.created))
        try:
            if self.initial_profiles:
                added = added_names(self.initial_profiles, self.control.inventory().profiles)
        except ProbeError as error:
            undo["inventory_error"] = str(error)
        alone = undo.setdefault("left_alone", {})
        alone["profiles_in_terminal"] = [name for name in added if not self.ours(name)]
        for name in added:
            if not self.ours(name):
                continue
            if name in self.initial_profiles:
                undo["delete"][name] = "not deleted: a profile that was there before has the same name"
                continue
            answer = self.control.delete(name)
            undo["delete"][name] = "deleted" if answer.ok else answer.err
        try:
            left = self.control.inventory()
            undo["left_in_terminal"] = ([name for name in added_names(self.initial_profiles, left.profiles) if self.ours(name)]
                                        if self.initial_profiles else None)
            undo["selection_in_terminal"] = [left.default, left.startup]
        except ProbeError as error:
            undo["left_in_terminal"] = None
            undo["inventory_error"] = str(error)

    def undo(self) -> None:
        undo: Dict[str, Any] = {}
        self.results["undo"] = undo
        if not self.before:
            undo["nothing_started"] = True
            return
        self.restore_selection(undo)
        self.session.stop_recorders()
        if self.restoring:
            undo["windows"] = {tty: "left open: restore closes no windows" for tty in self.abandoned}
        else:
            self.claim_interrupted_import()
            undo["windows"] = self.close_windows()
        self.delete_added(undo)
        for name in undo["delete"]:
            self.stored_profile(name, wanted=False)
        after = self.export("after-delete")
        differences = preference_differences(self.before, after)
        undo["left_in_preferences"] = self.left_by_this_run(differences, after)["added_profiles"]
        final = after
        undo["mapping_lost"] = [name for name in mapped_profiles(self.before) if name not in mapped_profiles(after)]
        if not profiles_restored(self.left_by_this_run(differences, after)):
            undo["before_edit"] = differences
            profiles = after.setdefault(PROFILES_KEY, {})
            for name in differences["added_profiles"]:
                if self.ours(name):
                    del profiles[name]
            for name in differences["changed_profiles"] + differences["removed_profiles"]:
                profiles[name] = self.before[PROFILES_KEY][name]
            for key in differences["changed_selection"]:
                if not self.ours_alone(after.get(key)):
                    continue
                if key in self.before:
                    after[key] = self.before[key]
                else:
                    del after[key]
            self.preferences.replace(after, self.options.out / "preferences" / "undo-edit.plist")
            undo["edited_preferences"] = True
            final = self.export("after-undo")
            differences = preference_differences(self.before, final)
        undo["mapping_missing"] = [name for name in mapped_profiles(self.before) if name not in mapped_profiles(final)]
        self.preferences_edited = False
        left = self.left_by_this_run(differences, final)
        alone = undo.setdefault("left_alone", {})
        alone["profiles_in_preferences"] = [name for name in differences["added_profiles"] if name not in left["added_profiles"]]
        alone["selection"] = {key: final.get(key) for key in differences["changed_selection"] if key not in left["changed_selection"]}
        undo["differences"] = differences
        undo["profiles_restored"] = profiles_restored(left)
        self.save_state()
        self.note("undo", **undo)

    def left_by_this_run(self, differences: Dict[str, List[str]], settings: Dict[str, Any]) -> Dict[str, List[str]]:
        return dict(differences,
                    added_profiles=[name for name in differences["added_profiles"] if self.ours(name)],
                    changed_selection=[key for key in differences["changed_selection"] if self.ours_alone(settings.get(key))])

    def finish_session(self) -> None:
        said = self.session.stop_agent(self.control, QUIT_SCRIPT if self.options.restart_terminal else None)
        self.results.setdefault("undo", {})["helper_window"] = said

    def finish(self) -> None:
        self.finish_session()
        self.shot("end")
        if self.options.restart_terminal:
            time.sleep(3.0)
            self.results["undo"]["after_restart"] = self.restart_check()
        write_json(self.options.out / "results.json", self.results)
        (self.options.out / "results.md").write_text(render_table([self.results]), encoding="utf-8")

    def terminal_gone(self, timeout: float = 15.0) -> bool:
        deadline = time.time() + timeout
        while time.time() < deadline and self.tools.terminal_running():
            time.sleep(0.3)
        return not self.tools.terminal_running()

    def quit_terminal(self) -> bool:
        path = self.session.directory / "scripts" / "quit.applescript"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(QUIT_SCRIPT, encoding="ascii")
        self.tools.quit_terminal(path)
        return self.terminal_gone()

    def restart_check(self) -> Dict[str, Any]:
        check: Dict[str, Any] = {"quit": self.terminal_gone(8.0) or self.quit_terminal()}
        if not check["quit"]:
            check["note"] = "Terminal did not quit when asked; no key is sent to make it"
            return check
        check["after_quit"] = preference_differences(self.before, self.export("after-quit"))
        self.tools.open_in_terminal(None)
        time.sleep(4.0)
        check["quit_again"] = self.quit_terminal()
        differences = preference_differences(self.before, self.export("after-restart"))
        check["after_restart"] = differences
        check["profiles_restored"] = profiles_restored(differences)
        return check

    def run(self) -> Dict[str, Any]:
        try:
            self.prepare()
            for name, route in (("import", self.route_import), ("switch", self.route_switch), ("reimport", self.route_reimport)):
                try:
                    route()
                except Exception as error:
                    self.results["routes"].setdefault(name, {})["error"] = str(error) or repr(error)
                    self.note("route-error", route=name, error=repr(error), trace=traceback.format_exc())
                    if isinstance(error, KeysRefused):
                        raise
        except Exception as error:
            self.results["error"] = str(error) or repr(error)
            self.note("error", error=repr(error), trace=traceback.format_exc())
        except (Interrupted, KeyboardInterrupt) as error:
            self.results["error"] = str(error) or "stopped by SIGINT"
            self.note("interrupted", error=self.results["error"])
        finally:
            with shielded():
                self.wind_up()
        return self.results

    def wind_up(self) -> None:
        if "error" in self.results:
            self.scripts.abort()
        try:
            self.undo()
        except Exception as error:
            self.results.setdefault("undo", {})["error"] = str(error) or repr(error)
            self.note("undo-error", error=repr(error), trace=traceback.format_exc())
        self.finish()

    def adopt(self, state: Dict[str, Any], before: Dict[str, Any]) -> None:
        self.before = before
        self.restoring = True
        self.default_name = state["default"]
        self.startup_name = state["startup"]
        self.created = list(state["created"])
        self.imports = list(state.get("imports") or ([state["importing"]] if state.get("importing") else []))
        self.initial_profiles = list(state.get("initial_profiles") or [])
        self.selection_changed = bool(state.get("selection_changed"))
        self.preferences_edited = bool(state.get("preferences_edited"))
        self.base = state["default"] if state["base"] == "default" else ""
        self.abandoned = list(state.get("owned_ttys") or [])


def bytes_cell(value: Optional[str], note: str = "") -> str:
    if value is None:
        return "not run: " + note if note and not note.startswith("not run") else note or "not run"
    return "`%s`" % spaced_hex(value) if value else "nothing arrived"


def prompt_cell(name: str, result: Dict[str, Any]) -> str:
    route = result["routes"].get(name, {})
    if name == "import":
        dialogs = route.get("dialogs")
        if dialogs is None:
            return "none needed (`open` only); windows not inspected"
        return "none" if not dialogs else "; ".join(dialogs)
    said = []
    for attempt in result.get("automation", []):
        where = "inside Terminal" if attempt["origin"] == "agent" else "the calling process"
        if attempt["ok"]:
            said.append("none from %s (answered in %.1f s)" % (where, attempt["seconds"]))
        elif attempt["timed_out"]:
            said.append("from %s: no answer in %d s" % (where, attempt["seconds"]))
        else:
            said.append("from %s: %s" % (where, attempt["err"]))
    return "; ".join(said) or "not run"


def look_cell(name: str, route: Dict[str, Any], base: Dict[str, Any]) -> str:
    if "visible_differences" not in route:
        return "not run"
    changed = list(route["visible_differences"])
    if name == "import":
        changed += [key for key in route.get("stored_differences", []) if is_look_key(key)]
        changed += ["from the source profile: " + key for key in base.get("visible_differences", [])]
        changed += ["from the source profile: " + key for key in base.get("stored_differences", []) if is_look_key(key)]
    return "kept" if not changed else "changed: " + ", ".join(changed)


def name_cell(name: str, route: Dict[str, Any]) -> str:
    if name != "import":
        return "n/a"
    if route.get("replaced_in_place"):
        return "none: replaced in place"
    return "`%s`" % route["imported_name"] if route.get("imported_name") else "nothing imported"


def undo_cell(name: str, result: Dict[str, Any]) -> str:
    undo = result.get("undo") or {}
    route = result["routes"].get(name, {})
    if "differences" not in undo:
        return "nothing to undo" if undo.get("nothing_started") else "not run"
    said = []
    base = result.get("base") or {}
    if name == "reimport":
        if base.get("mode") == "temp":
            said.append("the mapping went with the temporary profile")
        elif undo.get("edited_preferences"):
            said.append("mapping taken out with `defaults import`")
        else:
            said.append("undo ran no `defaults import`")
    else:
        imported = route.get("imported_name") or result["routes"].get("import", {}).get("imported_name")
        outcome = (undo.get("delete") or {}).get(imported)
        if imported is None:
            said.append("nothing to delete")
        elif outcome == "deleted":
            said.append("`delete settings set` removed it")
        else:
            said.append("`delete settings set` failed (%s)" % outcome)
        if imported and imported in (undo.get("left_in_preferences") or []):
            said.append("still in the saved settings")
        if name == "switch" and "selection_restored" in route:
            said.append("default and startup set back" if route["selection_restored"] else "default and startup NOT set back")
    rewritten = [other for other in (undo.get("before_edit") or {}).get("changed_profiles", []) if other != base.get("profile")]
    if rewritten:
        said.append("Terminal had rewritten %s, put back with `defaults import`" % ", ".join("`%s`" % other for other in rewritten))
    if undo.get("mapping_lost"):
        said.append("the Shift+Return mapping was missing from %s after the delete" % ", ".join("`%s`" % other for other in undo["mapping_lost"]))
    if undo.get("mapping_missing"):
        said.append("Shift+Return mapping still missing in %s" % ", ".join("`%s`" % other for other in undo["mapping_missing"]))
    alone = undo.get("left_alone") or {}
    others = list(dict.fromkeys(alone.get("profiles_in_terminal", []) + alone.get("profiles_in_preferences", [])))
    kept = ["profile `%s`" % other for other in others]
    kept += ["%s = `%s`" % (key, value) for key, value in sorted((alone.get("selection") or {}).items())]
    if kept:
        said.append("not from this run, left alone: " + ", ".join(kept))
    if not undo.get("profiles_restored"):
        said.append("saved profiles differ")
    else:
        said.append("this run's changes are undone" if kept else "saved profiles as before")
    left = [tty for tty, how in (undo.get("windows") or {}).items() if how == SHARED_WINDOW]
    if left:
        said.append("%d probe tab(s) left open in a window with other tabs" % len(left))
    restart = undo.get("after_restart")
    if restart is not None and not restart.get("quit"):
        said.append("Terminal did not quit, so it was not reopened")
    elif restart is not None:
        said.append("same after reopening Terminal" if restart.get("profiles_restored") else "differs after reopening Terminal")
    return "; ".join(said)


def render_table(results: Sequence[Dict[str, Any]]) -> str:
    lines = [
        "| macOS | Route | Current tab | New window | Authorization prompt | Colours and font | Name given | Undo |",
        "| --- | --- | --- | --- | --- | --- | --- | --- |",
    ]
    for result in sorted(results, key=lambda item: [int(part) for part in item["system"]["macos"].split(".") if part.isdigit()]):
        for name in ROUTES:
            route = result["routes"].get(name)
            system = "%s (%s)" % (result["system"]["macos"], result["system"]["machine"])
            if route is None or "skipped" in route or ("error" in route and "current_tab" not in route and "new_window" not in route):
                why = (route or {}).get("skipped") or (route or {}).get("error") or result.get("error")
                lines.append("| %s | %s | %s | | | | | |" % (system, ROUTE_TITLES[name], "not run: " + why if why else "not run"))
                continue
            lines.append("| %s |" % " | ".join([
                system, ROUTE_TITLES[name], bytes_cell(route.get("current_tab"), route.get("error", "")),
                bytes_cell(route.get("new_window"), route.get("new_window_note") or route.get("error", "")),
                prompt_cell(name, result), look_cell(name, route, result.get("base") or {}), name_cell(name, route), undo_cell(name, result),
            ]))
    return "\n".join(lines) + "\n"


def make_keys(name: str, session_directory: Path, tools: Tools) -> Any:
    return SystemEventsKeys(session_directory, tools) if name == "system-events" else ManualKeys()


def require_macos() -> None:
    if sys.platform != "darwin":
        raise ProbeError("this drives Apple Terminal: it runs on macOS only")


def run_probe(session: Session, control: Any, scripts: Any, wanted: Sequence[str], out: Any) -> Dict[str, Any]:
    seen: Dict[str, str] = {}
    result: Dict[str, Any] = {"keys": seen, "tty": None}
    try:
        slot = session.command_window()
        result["tty"] = slot.tty
        time.sleep(0.6)
        for name in wanted:
            found = session.measure(slot, name)
            seen[name] = found.hex
            out.write("%-12s %s%s\n" % (name, spaced_hex(found.hex) or "nothing arrived", "  (%s)" % found.error if found.error else ""))
            if found.error:
                break
    except (Interrupted, KeyboardInterrupt) as error:
        result["error"] = str(error) or "stopped by SIGINT"
        scripts.abort()
    except ProbeError:
        scripts.abort()
        raise
    finally:
        with shielded():
            session.stop_recorders()
            if session.slots:
                session.start_agent(scripts)
            result["windows"] = session.close_owned(control, [slot.tty for slot in session.slots.values()])
            result["helper_window"] = session.stop_agent(control)
    return result


def command_probe(args: argparse.Namespace) -> int:
    require_macos()
    tools = Tools()
    if tools.screen_locked():
        raise ProbeError("the screen is locked: keys cannot reach Terminal")
    directory = args.out / "session"
    session = Session(directory, tools, make_keys(args.keys, directory, tools))
    scripts = Scripts(directory, tools, ["agent"])
    wanted = args.key or ["shift-return", "return"]
    with interruptible():
        result = run_probe(session, TerminalControl(scripts), scripts, wanted, sys.stdout)
    for tty, how in result["windows"].items():
        if how != "closed":
            sys.stderr.write("apple_terminal_keys: the probe window on %s was not closed: %s\n" % (tty, how))
    write_json(args.out / "probe.json", dict(result, system=tools.system()))
    return 0 if "error" not in result and all(result["keys"].get(name) for name in wanted) else 1


def experiment(args: argparse.Namespace) -> ReloadExperiment:
    tools = Tools()
    session_directory = args.out / "session"
    session = Session(session_directory, tools, make_keys(args.keys, session_directory, tools))
    origins = args.script_origin.split(",")
    if not origins or any(origin not in ("agent", "harness") for origin in origins):
        raise ProbeError("--script-origin is agent, harness or both with a comma")
    scripts = Scripts(session_directory, tools, origins)
    options = Options(out=args.out, base=args.base, source_profile=args.source_profile, set_default=args.set_default,
                      restart_terminal=args.restart_terminal, screenshots=args.screenshots, other_keys=not args.no_other_keys,
                      focus=not args.no_focus)
    return ReloadExperiment(options, tools, session, TerminalControl(scripts), Preferences(tools), scripts)


def command_reload(args: argparse.Namespace) -> int:
    require_macos()
    if not args.real_terminal:
        raise ProbeError("this adds and removes profiles in the Terminal that is running, and with --base default or "
                         "--set-default changes the default profile for a moment: pass --real-terminal to go ahead")
    if args.base == "default" and not args.set_default:
        raise ProbeError("--base default edits the default profile: it needs --set-default as well")
    run = experiment(args)
    with interruptible():
        results = run.run()
    sys.stdout.write(render_table([results]))
    return 1 if "error" in results else 0


def restore(run: ReloadExperiment, state: Dict[str, Any], before: Dict[str, Any]) -> Dict[str, Any]:
    run.adopt(state, before)
    for name in ("stop", "agent.json", "close.applescript"):
        stale = run.session.directory / name
        if stale.exists():
            stale.unlink()
    try:
        run.start_agent()
        run.undo()
    finally:
        with shielded():
            run.finish_session()
    return run.results["undo"]


def command_restore(args: argparse.Namespace) -> int:
    require_macos()
    state = read_json(args.out / "state.json")
    args.base = state["base"]
    args.source_profile = None
    args.set_default = False
    args.restart_terminal = False
    args.screenshots = False
    args.no_other_keys = True
    args.no_focus = True
    run = experiment(args)
    with interruptible():
        undo = restore(run, state, plistlib.loads((args.out / "preferences" / "before.plist").read_bytes()))
    print(json.dumps(undo, indent=1, sort_keys=True))
    return 0 if undo.get("profiles_restored") else 1


def command_agent(args: argparse.Namespace) -> int:
    sys.stdout.write("metacodes key probe: this window sends the probe's AppleScript to Terminal and closes when it is done.\n")
    sys.stdout.flush()
    return serve(args.session, Tools().osascript, args.max_seconds)


def command_table(args: argparse.Namespace) -> int:
    sys.stdout.write(render_table([read_json(path) for path in args.results]))
    return 0


RUNNER_ONLY = (
    "runs only on a GitHub macOS runner (GITHUB_ACTIONS=true, RUNNER_OS=macOS): it resets Terminal's "
    "automation grants or reads and drives Terminal on the machine it runs on"
)
FIRST_CALL = 5.0
CALL = 20.0
FOCUS_LIMIT = 15.0
FOCUS_GRACE = 5.0
PLAIN_HEX = "0d"
NEWLINE_HEX = NEWLINE_SEQUENCE.encode().hex()
ROUTE2_LINE = "Adds a profile to Terminal"
FRONT_SCRIPT = script('tell application "Terminal"', "\treturn tty of selected tab of front window", "end tell")
CONTENTS_ACTION = "return contents of target"
SESSION_ID_COMMAND = ["/bin/sh", "-c", 'printf %s "$TERM_SESSION_ID"']
ALL_KEYS = ("shift-return",) + OTHER_KEYS


def require_runner() -> None:
    if os.environ.get("GITHUB_ACTIONS") != "true" or os.environ.get("RUNNER_OS") != "macOS":
        raise ProbeError(RUNNER_ONLY)


def require_real(args: argparse.Namespace) -> None:
    if not args.real_terminal:
        raise ProbeError("this drives the Terminal that is running: pass --real-terminal to go ahead")


def answer_facts(answer: Answer) -> Dict[str, Any]:
    return {"ok": answer.ok, "seconds": answer.seconds, "timed_out": answer.timed_out, "err": answer.err,
            "out": answer.out, "origin": answer.origin}


def tcc_outcome(first: Dict[str, Any]) -> str:
    if first["ok"]:
        return "no prompt: answered in %.2f s" % first["seconds"]
    if first["timed_out"]:
        return "no answer in %.0f s: osascript was stopped at the limit (see the dialogs and the screen)" % first["seconds"]
    return "refused: %s" % first["err"]


def capture(tools: Tools, path: Path) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run([tools.screencapture, "-x", str(path)], capture_output=True)


def bundled_profiles(root: Path) -> List[Dict[str, Any]]:
    found: List[Dict[str, Any]] = []
    for path in sorted(root.rglob("*.terminal")):
        where = str(path.relative_to(root))
        try:
            with path.open("rb") as handle:
                profile = plistlib.load(handle)
        except Exception as error:
            found.append({"file": where, "unreadable": str(error)})
            continue
        found.append({"file": where, "name": profile.get("name"), "maps_shift_return": maps_shift_return(profile),
                      "RunCommandAsShell": profile.get("RunCommandAsShell"), "CommandString": profile.get("CommandString")})
    return found


def fresh_facts(settings: Dict[str, Any], bundled: Sequence[Dict[str, Any]]) -> Dict[str, Any]:
    profiles = settings.get(PROFILES_KEY) or {}
    default = settings.get(DEFAULT_KEY)
    return {
        "saved_profiles": sorted(profiles),
        "default": default,
        "startup": settings.get(STARTUP_KEY),
        "default_saved": default in profiles,
        "default_maps_shift_return": maps_shift_return(profiles.get(default)),
        "bundled": list(bundled),
        "bundled_has_default_name": any(item.get("name") == default for item in bundled),
    }


def command_fresh(args: argparse.Namespace) -> int:
    require_macos()
    require_runner()
    tools = Tools()
    facts: Dict[str, Any] = {"system": tools.system()}
    try:
        settings = Preferences(tools).export(args.out / "preferences.plist")
    except ProbeError as error:
        settings = {}
        facts["export_error"] = str(error)
    facts.update(fresh_facts(settings, bundled_profiles(tools.terminal)))
    write_json(args.out / "fresh.json", facts)
    sys.stdout.write(json.dumps(facts, indent=1, sort_keys=True, default=str) + "\n")
    return 0


def command_tcc(args: argparse.Namespace) -> int:
    require_macos()
    require_runner()
    require_real(args)
    tools = Tools()
    if tools.terminal_running():
        raise ProbeError("Terminal is already running: tcc-probe needs a Terminal that it starts itself, "
                         "so the dialogs it sees are its own")
    siblings = sorted(path.name for path in args.out.parent.iterdir()) if args.out.parent.is_dir() else []
    facts: Dict[str, Any] = {"terminal_running_at_start": False, "siblings_at_start": siblings}
    reset = subprocess.run(["/usr/bin/tccutil", "reset", "AppleEvents", DOMAIN], capture_output=True, text=True)
    facts["reset"] = {"rc": reset.returncode, "out": (reset.stdout + reset.stderr).strip()}
    directory = args.out / "session"
    session = Session(directory, tools, SystemEventsKeys(directory, tools))
    scripts = Scripts(directory, tools, ["agent"])
    control = TerminalControl(scripts)
    try:
        with interruptible():
            facts["agent_started"] = session.start_agent(scripts)
            if facts["agent_started"]:
                first = scripts.send("agent", "inventory", inventory_script(), FIRST_CALL)
                facts["first"] = answer_facts(first)
                facts["outcome"] = tcc_outcome(facts["first"])
                facts["dialogs_after_first"] = session.keys.dialogs()
                capture(tools, args.out / "screen-after-first.png")
                second = scripts.send("agent", "inventory", inventory_script(), CALL)
                facts["second"] = answer_facts(second)
                facts["dialogs_after_second"] = session.keys.dialogs()
    finally:
        with shielded():
            facts["helper_window"] = session.stop_agent(control)
            write_json(args.out / "tcc.json", facts)
    sys.stdout.write(json.dumps(facts, indent=1, sort_keys=True, default=str) + "\n")
    return 0


def typing_script(texts: Sequence[str], gap: float) -> str:
    lines = [
        'tell application "System Events"',
        "\tset frontName to name of first application process whose frontmost is true",
        '\tif frontName is not "Terminal" then error "refused: the frontmost application is " & frontName & ", not Terminal"',
    ]
    for text in texts:
        lines += ["\tkeystroke %s" % applescript_text(text), "\tdelay %s" % gap]
    lines.append("end tell")
    return script(*lines)


def focuser(control: Any) -> Any:
    def focus(slot: Slot) -> None:
        control.focus(slot.tty, window_title(slot.number))
    return focus


def contents_of(control: Any, tty: str) -> str:
    return control.scripts.ask("contents", tab_script(tty, CONTENTS_ACTION)).text()


def wait_for_tab(control: Any, profile: str, timeout: float) -> Optional[str]:
    deadline = time.time() + timeout
    while time.time() < deadline:
        found = [tty for tty, name in control.inventory().tabs.items() if name == profile]
        if found:
            return found[0]
        time.sleep(0.5)
    return None


def write_document(path: Path, profile: Dict[str, Any], tools: Tools) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("wb") as handle:
        plistlib.dump(profile, handle, fmt=plistlib.FMT_BINARY)
    tools.as_xml(path)


def stop_all_slots(session: Session) -> None:
    for slot in session.slots.values():
        if not (slot.path / "done.json").exists():
            stop_slot(slot)


def focus_cleanup(control: Any, session: Session, name: str, document: Path, window: Optional[Slot]) -> Dict[str, Any]:
    report: Dict[str, Any] = {}
    try:
        leftover = [tty for tty, profile in control.inventory().tabs.items() if profile == name]
    except ProbeError as error:
        leftover = []
        report["inventory_error"] = str(error)
    report["closed"] = {}
    for tty in leftover:
        answer = control.close(tty, [tty])
        report["closed"][tty] = answer.out if answer.ok else answer.err
    report["deleted"] = answer_facts(control.delete(name))
    document.unlink(missing_ok=True)
    try:
        stop_all_slots(session)
    except ProbeError as error:
        report["stop_error"] = str(error)
    if window is not None:
        report["probe_window"] = session.close_owned(control, [window.tty])
    return report


def run_focus(out: Path, tools: Tools, session: Session, control: Any, prefs: Any) -> Dict[str, Any]:
    before = prefs.export(out / "preferences" / "before.plist")
    source = (before.get(PROFILES_KEY) or {}).get(before.get(DEFAULT_KEY) or "")
    if source is None:
        raise ProbeError("Terminal's default profile is not in its saved settings")
    name = PROFILE_PREFIX + "focus-" + secrets.token_hex(3)
    markers = ["mkf%d" % number for number in range(1, 5)]
    document = out / "import" / (name + ".terminal")
    facts: Dict[str, Any] = {"profile": name, "markers": {}}
    window: Optional[Slot] = None
    try:
        with interruptible():
            window = shell_window(session)
            write_document(document, renamed(source, name), tools)
            focus = control.focus(window.tty, window_title(window.number))
            facts["focus"] = answer_facts(focus)
            if not focus.ok:
                raise ProbeError("Terminal would not bring the probe window forward: %s" % (focus.err or "no answer"))
            time.sleep(0.5)
            mark = len(window.lines())
            tools.open_in_terminal(document)
            facts["typing"] = session.keys.run("type", typing_script(markers, 0.4), 30.0)
            import_tty = wait_for_tab(control, name, 10.0)
            time.sleep(1.0)
            typed = "".join(json.loads(line)["hex"] for line in window.lines()[mark:])
            contents_probe = contents_of(control, window.tty)
            contents_import = contents_of(control, import_tty) if import_tty else ""
            for marker in markers:
                facts["markers"][marker] = {"in_probe_recorder": marker.encode().hex() in typed,
                                            "in_probe_tab": marker in contents_probe,
                                            "in_import_tab": marker in contents_import}
            facts["front_tty_before_close"] = control.scripts.ask("front", FRONT_SCRIPT).text().strip()
            facts["probe_tty"] = window.tty
            facts["import_tty"] = import_tty
            if import_tty:
                facts["import_close"] = answer_facts(control.close(import_tty, [import_tty]))
                facts["dialogs_after_close"] = session.keys.dialogs()
    finally:
        with shielded():
            facts["cleanup"] = focus_cleanup(control, session, name, document, window)
            try:
                facts["settings_differences"] = preference_differences(before, prefs.export(out / "preferences" / "after.plist"))
            except ProbeError as error:
                facts["settings_error"] = str(error)
            write_json(out / "focus.json", facts)
    return facts


def command_focus(args: argparse.Namespace) -> int:
    require_macos()
    require_runner()
    require_real(args)
    tools = Tools()
    directory = args.out / "session"
    session = Session(directory, tools, SystemEventsKeys(directory, tools))
    scripts = Scripts(directory, tools, ["agent", "harness"], first_timeout=FOCUS_LIMIT, timeout=FOCUS_LIMIT, grace=FOCUS_GRACE)
    control = TerminalControl(scripts)
    try:
        session.start_agent(scripts)
        facts = run_focus(args.out, tools, session, control, Preferences(tools))
    finally:
        with shielded():
            session.stop_agent(control)
    sys.stdout.write(json.dumps(facts, indent=1, sort_keys=True, default=str) + "\n")
    return 0


def summary_of(profile: Optional[Dict[str, Any]]) -> Optional[str]:
    if profile is None:
        return None
    return hashlib.sha256(plistlib.dumps(profile, fmt=plistlib.FMT_BINARY, sort_keys=True)).hexdigest()


def stop_slot(slot: Slot, timeout: float = 10.0) -> None:
    (slot.path / "stop").touch()
    deadline = time.time() + timeout
    while time.time() < deadline and not (slot.path / "done.json").exists():
        time.sleep(0.1)
    if not (slot.path / "done.json").exists():
        raise ProbeError("the recorder in the tab on %s did not stop in %d s" % (slot.tty, timeout))


def shell_window(session: Session) -> Slot:
    line = shlex.join(session.recorder_argv()) + ' ; exec "${SHELL:-/bin/zsh}" -l'
    session.tools.open_in_terminal(session.command_file("shell-" + secrets.token_hex(3), ["/bin/sh", "-c", line]))
    return session.new_slot()


def resume_recorder(session: Session, control: Any, tty: str) -> Slot:
    control.run_in_tab(tty, shlex.join(session.recorder_argv())).text()
    return session.new_slot()


def run_in_window(control: Any, tty: str, argv: Sequence[str], out: Path, timeout: float = 60.0) -> Dict[str, Any]:
    marker = out.with_name(out.name + ".rc")
    marker.unlink(missing_ok=True)
    out.parent.mkdir(parents=True, exist_ok=True)
    line = "%s > %s 2>&1; echo $? > %s" % (shlex.join(argv), shlex.quote(str(out)), shlex.quote(str(marker)))
    control.run_in_tab(tty, line).text()
    deadline = time.time() + timeout
    while time.time() < deadline and not marker.exists():
        time.sleep(0.2)
    if not marker.exists():
        raise ProbeError("%s did not finish in %d s in the tab on %s" % (argv[0], timeout, tty))
    text = out.read_text(encoding="utf-8", errors="replace") if out.exists() else ""
    return {"rc": int(marker.read_text().strip() or -1), "out": text.rstrip("\n")}


def profile_named(settings: Dict[str, Any], name: str) -> Optional[Dict[str, Any]]:
    return (settings.get(PROFILES_KEY) or {}).get(name)


def quit_and_reopen(tools: Tools, directory: Path) -> bool:
    path = directory / "scripts" / "quit-product.applescript"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(QUIT_SCRIPT, encoding="ascii")
    tools.quit_terminal(path)
    deadline = time.time() + 20.0
    while time.time() < deadline and tools.terminal_running():
        time.sleep(0.3)
    if tools.terminal_running():
        return False
    tools.open_in_terminal(None)
    time.sleep(5.0)
    return True


class Round:
    def __init__(self, binary: Path, out: Path, tools: Tools, session: Any = None, control: Any = None,
                 prefs: Any = None) -> None:
        self.binary = [str(binary)]
        self.out = out
        self.state = out / "state"
        self.tools = tools
        self.session = session if session is not None else Session(out / "session", tools, SystemEventsKeys(out / "session", tools))
        self.scripts = Scripts(out / "session", tools, ["agent", "harness"])
        self.harness: Any = control if control is not None else TerminalControl(Scripts(out / "session", tools, ["harness"]))
        self.control: Any = control if control is not None else TerminalControl(self.scripts)
        self.prefs = prefs if prefs is not None else Preferences(tools)
        self.before: Dict[str, Any] = {}
        self.seen: Dict[str, Any] = {"errors": []}
        self.probe: Optional[Slot] = None
        self.untouched: Optional[Slot] = None
        self.new_window: Optional[Slot] = None
        self.setup_started = False
        self.restore_ok = False

    def cmd(self, *args: str) -> List[str]:
        return self.binary + ["--state-dir", str(self.state), "terminal-setup", *args]

    def press(self, slot: Slot, key: str) -> str:
        seen = self.session.measure(slot, key, focuser(self.control))
        if seen.error:
            self.seen["errors"].append("%s was not pressed: %s" % (KEYS[key].label, seen.error))
        return seen.hex

    def keys_of(self, slot: Slot) -> Dict[str, str]:
        return {key: self.press(slot, key) for key in ALL_KEYS}

    def run(self, reopen: bool) -> Dict[str, Any]:
        self.before = self.prefs.export(self.out / "preferences" / "before.plist")
        mapped = mapped_profiles(self.before)
        if mapped:
            raise ProbeError("a profile already maps Shift+Return (%s): the check needs a Terminal that was not set up"
                             % ", ".join(mapped))
        try:
            with interruptible():
                self.body(reopen)
        except (ProbeError, Interrupted) as error:
            self.seen["errors"].append(str(error))
        except Exception as error:
            self.seen["errors"].append("%s: %s" % (type(error).__name__, error))
        finally:
            with shielded():
                self.wind_up()
        return self.seen

    def body(self, reopen: bool) -> None:
        self.session.start_agent(self.scripts)
        self.untouched = self.session.command_window()
        self.probe = shell_window(self.session)
        tab = self.probe.tty
        stop_slot(self.probe)
        self.seen["dry_run"] = run_in_window(self.control, tab, self.cmd("--dry-run"), self.out / "dry-run.txt")
        if self.seen["dry_run"]["rc"] != 0:
            self.seen["errors"].append("terminal-setup --dry-run exited %d in the probe tab: %s"
                                       % (self.seen["dry_run"]["rc"], self.seen["dry_run"]["out"]))
            return
        self.seen["wired"] = ROUTE2_LINE in self.seen["dry_run"]["out"]
        if not self.seen["wired"]:
            return
        self.probe = resume_recorder(self.session, self.control, tab)
        self.seen["before"] = {"untouched": self.press(self.untouched, "shift-return"), "probe": self.keys_of(self.probe)}
        stop_slot(self.probe)
        self.setup_started = True
        self.seen["setup"] = run_in_window(self.control, tab, self.cmd(), self.out / "setup.txt")
        if self.seen["setup"]["rc"] != 0:
            raise ProbeError("terminal-setup exited %d in the probe tab" % self.seen["setup"]["rc"])
        self.seen["newline_state"] = run_in_window(self.control, tab, self.cmd("--newline-state"), self.out / "newline.txt")["out"]
        self.seen["front_is_probe"] = self.control.scripts.ask("front", FRONT_SCRIPT).text().strip() == tab
        diff = preference_differences(self.before, self.prefs.export(self.out / "preferences" / "after-setup.plist"))
        self.seen["diff_after_setup"] = diff
        copies = diff["added_profiles"]
        self.probe = resume_recorder(self.session, self.control, tab)
        self.new_window = self.session.command_window()
        self.seen["after"] = {"probe": self.keys_of(self.probe), "new_window": self.press(self.new_window, "shift-return"),
                              "untouched": self.press(self.untouched, "shift-return")}
        known = self.control.inventory()
        self.seen["left_import_windows"] = [other for other, profile in known.tabs.items()
                                            if profile in copies and other not in (tab, self.new_window.tty)]
        if reopen:
            self.reopen_check(copies)
        else:
            self.restore_check(tab)

    def settle_restore(self, result: Dict[str, Any], diff: Dict[str, Any]) -> None:
        if result["rc"] == 0 and profiles_restored(diff):
            self.restore_ok = True
            return
        self.seen["rollback"] = self.rollback()

    def step(self, report: Dict[str, Any], label: str, action: Any, *args: Any) -> Optional[bool]:
        try:
            answer = action(*args)
        except ProbeError as error:
            report["errors"].append("%s: %s" % (label, error))
            return None
        if not answer.ok:
            report["errors"].append("%s: %s" % (label, answer.err or "failed"))
        return answer.ok

    def rollback(self) -> Dict[str, Any]:
        report: Dict[str, Any] = {"errors": [], "switched": {}, "deleted": {}, "selected": None, "needed": False, "in_terminal": False}
        try:
            report["needed"] = not profiles_restored(
                preference_differences(self.before, self.prefs.export(self.out / "preferences" / "before-rollback.plist")))
        except ProbeError as error:
            report["errors"].append("export before rollback: %s" % error)
        base_default = self.before.get(DEFAULT_KEY)
        base_startup = self.before.get(STARTUP_KEY) or base_default
        known = set(self.before.get(PROFILES_KEY) or {})
        try:
            seen = self.harness.inventory()
        except ProbeError as error:
            report["errors"].append("inventory: %s" % error)
            seen = None
        if seen is not None:
            added = [name for name in seen.profiles if name not in known]
            for tty, profile in seen.tabs.items():
                if profile in added:
                    report["switched"][tty] = self.step(report, "switch %s" % tty, self.harness.switch, tty, base_default)
            if (seen.default, seen.startup) != (base_default, base_startup):
                report["selected"] = self.step(report, "select", self.harness.select, base_default, base_startup)
            for name in added:
                report["deleted"][name] = self.step(report, "delete %s" % name, self.harness.delete, name)
        try:
            report["in_terminal"] = profiles_restored(
                preference_differences(self.before, self.prefs.export(self.out / "preferences" / "after-rollback-in-terminal.plist")))
        except ProbeError as error:
            report["errors"].append("export after the steps inside Terminal: %s" % error)
        try:
            self.prefs.replace(self.before, self.out / "preferences" / "rollback.plist")
        except ProbeError as error:
            report["errors"].append("defaults import: %s" % error)
        try:
            report["diff"] = preference_differences(self.before, self.prefs.export(self.out / "preferences" / "after-rollback.plist"))
        except ProbeError as error:
            report["errors"].append("export after rollback: %s" % error)
        return report

    def restore_check(self, tab: str) -> None:
        assert self.probe is not None and self.new_window is not None and self.untouched is not None
        stop_slot(self.probe)
        self.seen["restore"] = run_in_window(self.control, tab, self.cmd("--restore"), self.out / "restore.txt")
        self.probe = resume_recorder(self.session, self.control, tab)
        self.seen["restored"] = {"probe": self.press(self.probe, "shift-return"),
                                 "new_window": self.press(self.new_window, "shift-return"),
                                 "untouched": self.press(self.untouched, "shift-return")}
        diff = preference_differences(self.before, self.prefs.export(self.out / "preferences" / "after-restore.plist"))
        self.seen["diff_after_restore"] = diff
        self.settle_restore(self.seen["restore"], diff)

    def quiet_for_quit(self) -> None:
        assert self.untouched is not None and self.new_window is not None
        stop_all_slots(self.session)
        self.seen["closed_before_quit"] = self.session.close_owned(self.control, [self.untouched.tty, self.new_window.tty])
        self.seen["helper_before_quit"] = self.session.stop_agent(self.control)
        self.wait_for_helper_to_close()

    def wait_for_helper_to_close(self, timeout: float = 10.0) -> None:
        helper = self.session.agent_tty()
        gone = helper is None
        deadline = time.time() + timeout
        while not gone and time.time() < deadline:
            gone = helper not in self.harness.inventory().tabs
            if not gone:
                time.sleep(0.3)
        if not gone:
            raise ProbeError("the helper window did not close in %d s: Terminal would wait on it when it quits" % timeout)
        time.sleep(1.5)

    def next_session(self, name: str) -> Session:
        following = Session(self.out / name, self.tools, self.session.keys)
        following.strays = list(self.session.strays)
        return following

    def reopen_check(self, copies: List[str]) -> None:
        assert self.probe is not None
        if not copies:
            raise ProbeError("the setup added no profile to reopen Terminal with")
        name = copies[0]
        tab = self.probe.tty
        stop_slot(self.probe)
        session_ids: Dict[str, Any] = {"before": run_in_window(self.control, tab, SESSION_ID_COMMAND,
                                                               self.out / "session-id-before.txt")["out"]}
        self.seen["session_id"] = session_ids
        before_quit = self.prefs.export(self.out / "preferences" / "before-quit.plist")
        summary_before = summary_of(profile_named(before_quit, name))
        self.quiet_for_quit()
        self.seen["quit"] = quit_and_reopen(self.tools, self.session.directory)
        if not self.seen["quit"]:
            raise ProbeError("Terminal did not quit and reopen: the check stops here")
        self.control = self.harness
        self.session = self.next_session("session-after-reopen")
        after_reopen = self.prefs.export(self.out / "preferences" / "after-reopen.plist")
        self.seen["reopen"] = {
            "diff_after_reopen": preference_differences(self.before, after_reopen),
            "summary_same": summary_of(profile_named(after_reopen, name)) == summary_before,
            "profile_same": profile_named(after_reopen, name) == profile_named(before_quit, name),
        }
        restored = [other for other, profile in self.control.inventory().tabs.items() if profile == name]
        self.session.strays += restored
        self.seen["reopen"]["restored_tab"] = bool(restored)
        if restored:
            session_ids["after"] = run_in_window(self.control, restored[0], SESSION_ID_COMMAND,
                                                 self.out / "session-id-after.txt")["out"]
        self.new_window = shell_window(self.session)
        self.seen["reopen"]["new_window"] = self.press(self.new_window, "shift-return")
        stop_slot(self.new_window)
        self.seen["restore"] = run_in_window(self.control, self.new_window.tty, self.cmd("--restore"),
                                             self.out / "restore-after-reopen.txt")
        self.new_window = resume_recorder(self.session, self.control, self.new_window.tty)
        self.seen["restored"] = {"new_window": self.press(self.new_window, "shift-return")}
        diff = preference_differences(self.before, self.prefs.export(self.out / "preferences" / "after-restore.plist"))
        self.seen["diff_after_restore"] = diff
        self.settle_restore(self.seen["restore"], diff)

    def wind_up(self) -> None:
        if self.seen["errors"]:
            for owner in (self.control, self.harness):
                owner.scripts.abort()
        try:
            stop_all_slots(self.session)
        except ProbeError as error:
            self.seen["errors"].append("cleanup: %s" % error)
        try:
            ttys = [slot.tty for slot in self.session.slots.values()] + self.session.strays
            self.seen["windows"] = self.session.close_owned(self.control, ttys)
            self.seen["helper_window"] = self.session.stop_agent(self.control)
        except ProbeError as error:
            self.seen["errors"].append("cleanup: %s" % error)
        if self.setup_started and not self.restore_ok and "rollback" not in self.seen:
            self.seen["cleanup_restore"] = self.cleanup_restore()

    def cleanup_restore(self) -> Dict[str, Any]:
        report: Dict[str, Any] = {}
        window: Optional[Slot] = None
        restored = False
        try:
            window = shell_window(self.session)
            stop_slot(window)
            report["restore"] = run_in_window(self.harness, window.tty, self.cmd("--restore"), self.out / "cleanup-restore.txt")
            report["diff"] = preference_differences(self.before, self.prefs.export(self.out / "preferences" / "after-cleanup.plist"))
            restored = report["restore"]["rc"] == 0 and profiles_restored(report["diff"])
        except ProbeError as error:
            report["error"] = str(error)
        finally:
            with shielded():
                report["window"] = self.close_cleanup_window(window)
        if not restored:
            report["rollback"] = self.rollback()
        return report

    def close_cleanup_window(self, window: Optional[Slot]) -> Dict[str, str]:
        if window is None:
            return {}
        try:
            stop_slot(window)
        except ProbeError as error:
            report = {window.tty: "recorder did not stop: %s" % error}
        else:
            report = {}
        try:
            closed = self.session.close_owned(self.harness, [window.tty])
        except ProbeError as error:
            closed = {window.tty: str(error)}
        report.update(closed)
        return report


def not_wired_status() -> str:
    return ("not wired: terminal-setup --dry-run in the tab printed no %r line, so this binary does not take route 2; "
            "nothing was changed" % ROUTE2_LINE)


def describe_rollback(problems: List[str], label: str, rollback: Dict[str, Any]) -> None:
    diff = rollback.get("diff")
    if diff is None or not profiles_restored(diff):
        problems.append("%s: the saved settings still differ from before setup after the rollback" % label)
    elif not rollback.get("needed"):
        return
    elif rollback.get("in_terminal"):
        problems.append("%s did not return the saved settings: they were put back inside Terminal" % label)
    else:
        problems.append("%s did not return the saved settings: they were rolled back with defaults import" % label)


def product_problems(seen: Dict[str, Any]) -> List[str]:
    problems = list(seen.get("errors", []))
    if seen.get("wired") is False:
        return problems

    def expect(label: str, got: Any, want: Any) -> None:
        if got != want:
            problems.append("%s: got %r, expected %r" % (label, got, want))

    before = seen.get("before")
    after = seen.get("after")
    if before is None:
        problems.append("nothing was measured before the setup")
    else:
        expect("before setup, Shift+Return in the untouched window", before["untouched"], PLAIN_HEX)
        expect("before setup, Shift+Return in the probe tab", before["probe"]["shift-return"], PLAIN_HEX)
    if after is not None and before is not None:
        for key in OTHER_KEYS:
            expect("after setup, %s in the probe tab" % key, after["probe"][key], before["probe"][key])
        expect("after setup, Shift+Return in the probe tab", after["probe"]["shift-return"], NEWLINE_HEX)
        expect("after setup, Shift+Return in the new window", after["new_window"], NEWLINE_HEX)
        expect("after setup, Shift+Return in the untouched window", after["untouched"], PLAIN_HEX)
    if "setup" in seen:
        expect("terminal-setup exit code", seen["setup"]["rc"], 0)
    if "newline_state" in seen:
        expect("--newline-state in the probe tab", seen["newline_state"], "shift-enter")
    if "front_is_probe" in seen:
        expect("the front window after setup is the probe tab", seen["front_is_probe"], True)
    diff = seen.get("diff_after_setup")
    if diff is not None:
        if len(diff["added_profiles"]) != 1:
            problems.append("setup should add one profile, it added %r" % diff["added_profiles"])
        expect("profiles changed by setup", diff["changed_profiles"] + diff["removed_profiles"], [])
        expect("selection changed by setup", diff["changed_selection"], [DEFAULT_KEY, STARTUP_KEY])
    if seen.get("left_import_windows"):
        problems.append("the import opened a window that is still open: %r" % seen["left_import_windows"])
    if "restore" in seen:
        expect("terminal-setup --restore exit code", seen["restore"]["rc"], 0)
    restored = seen.get("restored")
    if restored is not None:
        for label, hexed in restored.items():
            expect("after restore, Shift+Return in the %s" % label.replace("_", " "), hexed, PLAIN_HEX)
    if "diff_after_restore" in seen:
        expect("saved profiles after restore still differ from before setup", profiles_restored(seen["diff_after_restore"]), True)
    if "rollback" in seen:
        describe_rollback(problems, "terminal-setup --restore", seen["rollback"])
    cleanup = seen.get("cleanup_restore")
    if cleanup is not None:
        if "error" in cleanup:
            problems.append("the cleanup restore did not finish: %s" % cleanup["error"])
        elif cleanup["restore"]["rc"] != 0:
            problems.append("the cleanup restore exited %d" % cleanup["restore"]["rc"])
        if "rollback" in cleanup:
            describe_rollback(problems, "the cleanup restore", cleanup["rollback"])
        for tty, outcome in cleanup.get("window", {}).items():
            if outcome != "closed":
                problems.append("the cleanup window on %s did not close: %s" % (tty, outcome))
    reopen = seen.get("reopen")
    if reopen is not None:
        expect("the copy's saved summary after reopening Terminal", reopen["summary_same"], True)
        expect("the copy's saved profile after reopening Terminal", reopen["profile_same"], True)
        expect("after reopening Terminal, Shift+Return in a new window (the copy is still the default)", reopen["new_window"], NEWLINE_HEX)
    session_id = seen.get("session_id", {})
    if "after" in session_id:
        expect("TERM_SESSION_ID of the restored tab after reopening Terminal", session_id["after"], session_id.get("before"))
    return problems


def product_facts(binary: Path, out: Path, tools: Tools, reopen: bool, session: Any = None, control: Any = None,
                  prefs: Any = None) -> Dict[str, Any]:
    facts: Dict[str, Any] = {"binary": str(binary), "reopen": reopen}
    try:
        seen = Round(binary, out, tools, session, control, prefs).run(reopen)
    except ProbeError as error:
        seen = {"errors": [str(error)]}
    facts["seen"] = seen
    facts["problems"] = product_problems(seen)
    if seen.get("wired") is False:
        facts["status"] = not_wired_status()
    elif "dry_run" in seen and "wired" not in seen:
        facts["status"] = "dry run failed: nothing was changed"
    elif "wired" not in seen:
        facts["status"] = "not checked"
    else:
        facts["status"] = "wired: %d problem(s)" % len(facts["problems"])
        facts["system"] = tools.system()
    return facts


def product_exit(facts: Dict[str, Any]) -> int:
    return 1 if facts["problems"] else 0


def product_table(facts: Dict[str, Any]) -> str:
    rows = ["| Check | Result |", "| --- | --- |", "| Status | %s |" % facts.get("status", "")]
    for problem in facts.get("problems", []):
        rows.append("| problem | %s |" % problem.replace("|", "\\|"))
    return "\n".join(rows) + "\n"


def command_product(args: argparse.Namespace) -> int:
    require_macos()
    require_runner()
    require_real(args)
    if not args.binary.is_file() or not os.access(args.binary, os.X_OK):
        raise ProbeError("--binary is not an executable file: %s" % args.binary)
    facts = product_facts(args.binary, args.out, Tools(), args.reopen)
    write_json(args.out / "product.json", facts)
    table = product_table(facts)
    (args.out / "product.md").write_text(table, encoding="utf-8")
    sys.stdout.write(table)
    return product_exit(facts)


def parser() -> argparse.ArgumentParser:
    top = argparse.ArgumentParser(description="Press keys in Apple Terminal and read the bytes its tty receives.")
    commands = top.add_subparsers(dest="command", required=True)

    def driving(command: argparse.ArgumentParser) -> None:
        command.add_argument("--out", type=Path, required=True, help="directory for the session files and the results")
        command.add_argument("--keys", choices=("system-events", "manual"), default="system-events",
                             help="who presses the keys: System Events (needs Accessibility) or you, when asked")

    probe = commands.add_parser("probe", help="open a Terminal window, press keys, print the bytes each one sent")
    driving(probe)
    probe.add_argument("--key", action="append", choices=sorted(KEYS), help="a key to press (repeatable)")
    probe.set_defaults(run=command_probe)

    reload_ = commands.add_parser("reload-experiment", help="does a profile change reach a running Terminal without reopening it")
    driving(reload_)
    reload_.add_argument("--real-terminal", action="store_true", help="confirm that the running Terminal may be driven")
    reload_.add_argument("--base", choices=("temp", "default"), default="temp",
                         help="the profile under test: a temporary copy (default) or the default profile itself")
    reload_.add_argument("--source-profile", help="the profile the temporary copy is made from (default: the default profile)")
    reload_.add_argument("--set-default", action="store_true", help="also make the imported profile default and startup, then set both back")
    reload_.add_argument("--restart-terminal", action="store_true", help="quit and reopen Terminal at the end to see what it kept")
    reload_.add_argument("--screenshots", action="store_true", help="save a screenshot at each step")
    reload_.add_argument("--no-other-keys", action="store_true", help="skip F5, Shift+Right and Option+Left")
    reload_.add_argument("--no-focus", action="store_true", help="do not bring the probe window forward before a key (keys sent to a window by other means)")
    reload_.add_argument("--script-origin", default="agent,harness",
                         help="where the AppleScript for Terminal runs: agent (a window inside Terminal), harness (this process)")
    reload_.set_defaults(run=command_reload)

    restore = commands.add_parser("restore", help="undo what an interrupted reload-experiment left behind")
    driving(restore)
    restore.add_argument("--script-origin", default="agent,harness")
    restore.set_defaults(run=command_restore)

    table = commands.add_parser("table", help="print the result table of one or more results.json files")
    table.add_argument("results", type=Path, nargs="+")
    table.set_defaults(run=command_table)

    fresh = commands.add_parser("fresh-probe", help="(runner only) read Terminal's saved profiles and the built-in ones before anything changed them")
    fresh.add_argument("--out", type=Path, required=True)
    fresh.set_defaults(run=command_fresh)

    tcc = commands.add_parser("tcc-probe", help="(runner only) reset Terminal's Apple events grant and time the first AppleScript sent from inside Terminal")
    tcc.add_argument("--out", type=Path, required=True)
    tcc.add_argument("--real-terminal", action="store_true", help="confirm that the running Terminal may be driven")
    tcc.set_defaults(run=command_tcc)

    focus = commands.add_parser("focus-probe", help="(runner only) send keys to the window that was in front while Terminal opens an import")
    focus.add_argument("--out", type=Path, required=True)
    focus.add_argument("--real-terminal", action="store_true", help="confirm that the running Terminal may be driven")
    focus.set_defaults(run=command_focus)

    product = commands.add_parser("product-check", help="(runner only) run terminal-setup in a Terminal tab and check the route 2 result")
    product.add_argument("--out", type=Path, required=True)
    product.add_argument("--binary", type=Path, required=True, help="the metacodes binary to run")
    product.add_argument("--real-terminal", action="store_true", help="confirm that the running Terminal may be driven")
    product.add_argument("--reopen", action="store_true", help="quit and reopen Terminal after the setup, before the undo")
    product.set_defaults(run=command_product)

    recorder = commands.add_parser("record", help="(runs inside Terminal) record the bytes this tty receives")
    recorder.add_argument("--session", type=Path, required=True)
    recorder.add_argument("--max-seconds", type=float, default=900.0)
    recorder.set_defaults(run=lambda args: record(args.session, args.max_seconds))

    agent = commands.add_parser("agent", help="(runs inside Terminal) send the session's AppleScript from inside Terminal")
    agent.add_argument("--session", type=Path, required=True)
    agent.add_argument("--max-seconds", type=float, default=900.0)
    agent.set_defaults(run=command_agent)
    return top


def main(argv: Optional[Sequence[str]] = None) -> int:
    args = parser().parse_args(argv)
    if hasattr(args, "out"):
        args.out = args.out.resolve()
    try:
        return args.run(args)
    except ProbeError as error:
        sys.stderr.write("apple_terminal_keys: %s\n" % error)
        return 2
    except Interrupted as error:
        sys.stderr.write("apple_terminal_keys: %s\n" % error)
        return 130


if __name__ == "__main__":
    sys.exit(main())
