# Terminal setup

In the metacodes prompt, Enter submits and Shift+Enter starts a new line;
Ctrl+Enter starts a new line in a draft where the terminal reports it apart
from Enter, and at an empty prompt during a reply sends the next queued
message into the running turn (Tab does so where the terminal does not tell
Ctrl+Enter apart from Enter). A
terminal can only report Shift+Enter when it tells it apart from Enter, and
not every terminal does. Ctrl+J starts a new line with no setup: a terminal
sends it as the line feed byte (`0a`), which is not the byte Enter sends
(`0d`). Ctrl+M sends `0d` and submits. When the footer says
`ctrl + j for newline` or `\ + ⏎ for newline`, Shift+Enter submits in this
terminal; the footer names the key that inserts the line break instead
([the footer hint](#the-footer-hint)), and ending a line with `\` and pressing
Enter always does.
`/terminal-setup` (or `metacodes terminal-setup`) makes Shift+Enter work where
the terminal's own settings can. Further down: [selecting text with
the mouse](#selecting-text-with-the-mouse) while metacodes runs,
[multiplexers and remote sessions](#multiplexers-and-remote-sessions) (tmux,
GNU screen, Zellij, mosh, SSH), and [stopping it and dumb
terminals](#stopping-it-and-dumb-terminals).

| Terminal | Shift+Enter without setup | Ctrl+J | What `/terminal-setup` does |
| --- | --- | --- | --- |
| iTerm2, WezTerm, Ghostty, kitty, Warp | newline (metacodes turns on the Kitty keyboard protocol) | newline | nothing; says so |
| Other terminals that answer the keyboard-protocol query at startup | newline | newline | nothing; says so (in the TUI, which has the answer) |
| Apple Terminal | submits | newline | maps Shift+Return in the default profile |
| VS Code, Cursor, Windsurf, VSCodium, other VS Code builds | submits | newline where the editor passes the key on (see below) | adds a `keybindings.json` entry |
| tmux, anything else | depends on the terminal | newline | explains the manual setup; changes nothing |

A line feed reaches the prompt as a line break however it arrives: typed as
Ctrl+J, sent by a terminal for Shift+Enter (Warp does without the keyboard
protocol), or written to the terminal by a script. A script that drives the
prompt ends a message with a carriage return (`\r`, what Enter sends), not
with `\n`. Line input is unchanged: a piped line, and a line typed on a dumb
terminal, still end at the line feed and are sent.

VS Code binds Ctrl+J to View: Toggle Panel on Windows and Linux, and its
terminal keeps the keys of that command for the editor, so there Ctrl+J may
not reach metacodes until the binding is changed (inferred from VS Code's
default settings, not measured).

Both setups make Shift+Enter send Esc followed by Return (`ESC CR`, the bytes
`1b 0d`), which metacodes reads as a newline. It is the sequence Claude Code's
VS Code binding sends, so a binding Claude Code installed already counts.

metacodes takes `ESC CR` for a newline only when the two bytes arrive together,
as a terminal writes them for one key press. An Esc you press and then an
Enter are two keys even when they come quickly: in reverse search Esc still
cancels. Pasted text
keeps its line breaks. Terminals that send `ESC CR` for Alt+Enter (xterm, VTE
terminals such as GNOME Terminal, Konsole, Alacritty) now get a newline from
Alt+Enter too.

One limit is inferred, not measured: a connection that delivers keys in bursts,
such as mosh or an SSH session over a link that loses packets, can bring an Esc
and an Enter pressed in quick succession in one batch. metacodes then reads
them as `ESC CR`, a newline, instead of Esc followed by Enter.

```sh
/terminal-setup                 # in the TUI: set up this terminal
/terminal-setup status          # say what it would change, change nothing
/terminal-setup restore         # undo what it set up

metacodes terminal-setup [--dry-run | --restore]
                         [--terminal apple-terminal|vscode|vscode-insiders|cursor|windsurf|vscodium]
                         [--keybindings <keybindings.json>]
metacodes terminal-setup --newline-state   # print the newline key for this terminal (see "The footer hint")
metacodes terminal-setup --ask-again       # forget the answers to the terminal setup question asked at startup
```

Without `--terminal`, the command sets up the terminal it runs in (from
`TERM_PROGRAM` and the variables VS Code sets). `--terminal` sets up another
one, for example Apple Terminal from iTerm2. Before it changes anything it
prints the file it will change, what it adds and where the backup goes.

## Apple Terminal

It adds Shift+Return → `ESC CR` to the key map (Settings › Profiles ›
Keyboard) of the profile new windows use (`Default Window Settings`, and
`Startup Window Settings` when that is another profile). Nothing else in the
settings changes.

- **Restart Terminal right away, before changing its settings.** Terminal
  reads its profiles when it starts: until you quit it (⌘Q) and open it again,
  this window and any new one still send a plain Return. Quit Terminal before
  changing Terminal's settings or profiles — modifying a profile while Terminal
  is still running can cause Terminal to write its in-memory profiles back over
  the saved mapping. The footer says `ctrl + j for newline` until then.
- **A profile without its own key map gets a copy of the built-in one.** A
  profile's key map replaces Terminal's built-in map as a whole, so a map
  holding only Shift+Return would turn off F1–F20, Shift+arrows and
  Option+arrows. The command copies the built-in map
  (`Terminal.app/Contents/Resources/keyMappings.plist`) into the profile and
  adds Shift+Return to it; restore takes the copy out again.
- **An existing Shift+Return mapping is never replaced.** The command says what
  it sends and stops; remove it in the profile's Keyboard settings first.
- **It applies to every program in that profile.** Shift+Return sends Esc+Return
  to the shell and to other programs too; zsh, for one, inserts a line break
  instead of running the command.
- Windows that use another profile are not changed. Run the command again after
  making that profile the default, or add the mapping by hand. Which profile a
  window uses is not visible from inside it, so the footer assumes one of the
  profiles the command changed.
- A profile whose name contains a backslash or starts with `@` cannot be changed
  by the command (the settings tools cannot address it; macOS 15's `plutil`
  aborts on the latter); the command says so.
- After a macOS update that changes Terminal's built-in key map, a copy the
  command made earlier keeps the old map, and restore then takes out only
  Shift+Return (the copy no longer matches the built-in map) and leaves that old
  copy in the profile. Remove it by hand in the profile's Keyboard settings
  (Restore Defaults), or import the backup.

The command uses only the system's own tools: `defaults export` and
`defaults import` for Terminal's settings (`com.apple.Terminal`), and `plutil`
for the edit.

## VS Code and its forks

It appends this entry to the user `keybindings.json` (on macOS
`~/Library/Application Support/<Code|Cursor|…>/User/`, on Linux
`~/.config/<…>/User/`, on Windows `%APPDATA%\<…>\User\`):

```json
{
    "key": "shift+enter",
    "command": "workbench.action.terminal.sendSequence",
    "args": { "text": "\u001b\r" },
    "when": "terminalFocus"
}
```

- VS Code picks the change up at once; there is nothing to restart.
- Comments, trailing commas and the existing entries' formatting are kept. A
  missing file is created; a file that is not a list of bindings is left alone.
- **A binding that already holds Shift+Enter in the terminal is not
  replaced**: one whose `when` names the terminal (`terminalFocus`, …) or has no
  `when` at all. The command shows it and stops.
- Which build runs the terminal comes from its `product.json` (found through
  `VSCODE_GIT_ASKPASS_MAIN`), so forks get their own folder; `VSCODE_PORTABLE`
  is honoured. For an install started with `--user-data-dir`, name the file:
  `--keybindings <file>`.
- **Profiles.** The entry goes into the Default profile's file. A window that
  uses a profile with keyboard shortcuts of its own reads that profile's
  `User/profiles/<id>/keybindings.json` instead (measured: such a window kept
  sending a plain Return). The command lists those profiles (from
  `User/globalStorage/storage.json`) with the `--keybindings` command for each,
  and the footer shows `shift + ⏎` only once every one of them has the entry,
  since which profile a window uses is not visible from inside it.
- A `keybindings.json` that is a symbolic link (home-manager, stow, chezmoi)
  stays a link: the file it points to is the one changed. If that file cannot be
  written (the Nix store), add the entry where it is managed. A link to nothing
  is left alone.
- In a remote window (Remote-SSH, WSL, a dev container, Codespaces) the key
  bindings live on the machine that shows the window, so the command prints
  the entry to add there instead.
- It applies to every program in the integrated terminal, as above.

## Backups and undo

Each change is backed up first, into `<state root>/terminal-setup/`
(`metacodes doctor` shows the state root): the whole of Terminal's settings as
`apple-terminal-<UTC time>.plist`, the `keybindings.json` as it was as
`<build>-keybindings-<UTC time>.json`. The same directory holds
`installed.json`, the record of what the command changed. The record names
each backup by its file name, so the paths the command prints follow the state
directory when it moves; a record that kept whole paths (0.18.1 and earlier) is
read the same way, by the file name alone.

The record is written before the change and kept in step with it. If it cannot
be read, nothing is changed (it would otherwise be saved over) until it is
fixed or moved away.

`/terminal-setup restore` (or `metacodes terminal-setup --restore`) undoes what
the record lists, and only that; `--terminal <name>` or `--keybindings <file>`
narrows it to that terminal or file, and naming one with nothing recorded is an
error. A file that does not parse any more is left as it is and stays in the
record, so the restore can be run again once the file is fixed.

- Apple Terminal: Shift+Return comes out of each profile it was added to; a key
  map the command copied in goes too, unless you edited other keys in it since.
  A Shift+Return mapping that sends something else by now is left alone. Quit
  and reopen Terminal for the change to take effect.
- VS Code: the entry the command added comes out; your own entries, comments
  and edits stay.

The backups stay. To put back all of Terminal's settings exactly as they were,
quit Terminal and run `defaults import com.apple.Terminal <backup>`; for
`keybindings.json`, copy the backup over it.

## The first-start question

In a terminal it can set up, `metacodes` asks once whether to do it. It asks
before the interface starts, after the update notice when there is one, so in
Apple Terminal you can quit and reopen Terminal with no session to lose:

```
Shift+Enter does not insert a newline in Apple Terminal yet.
metacodes can map Shift+Return in your default profile "Basic".
Terminal's settings are backed up first; undo with: metacodes terminal-setup --restore
  1. Set it up
  2. Not now
  3. Don't ask again
Choice [1]:
```

In a VS Code build the second line names the `keybindings.json` the binding
goes into.

It is asked only when all of these hold; otherwise nothing is asked and
nothing is printed:

- An interactive session is starting: no subcommand (`login`, `update`,
  `terminal-setup`, `doctor`, ...), no `-p` / `--print`, no other headless
  mode.
- Standard input, output and error are all terminals, and `TERM` is not
  `dumb`.
- It is not an SSH session (`SSH_CONNECTION` and `SSH_TTY` are unset or
  empty).
- Neither `METACODES_NO_PROBE` nor `METACODES_NO_TERMINAL_SETUP_OFFER` is
  set.
- The terminal is Apple Terminal or a local VS Code build, and setup has
  something to add there: `metacodes terminal-setup --newline-state` ends in
  `:setup-available`. A VS Code window on another machine and a session inside
  tmux are not asked.
- This terminal has no answer on record that ends the asking (below).

| Answer | What it does | Recorded as | Asked again |
| --- | --- | --- | --- |
| `1`, or Enter alone | runs what `/terminal-setup` runs, with the same backup and the same record | `yes` | no |
| `2`, anything else, or closing the terminal at the question | nothing | `later` | at the next start, once; after the second time, no more |
| `3` | nothing | `never` | no |

After `1`, Apple Terminal answers `Done. Quit Terminal (Cmd+Q) now and open it
again — before changing Terminal's settings or profiles — so Shift+Enter inserts
a newline.` and `In this window, Ctrl+J inserts a newline.`; a VS Code build
answers `Done. Shift+Enter inserts a newline in this terminal now.` When setup leaves the terminal alone or fails (Shift+Enter
is bound to something else already, a file cannot be written), it prints what
`/terminal-setup` prints for that, the session starts, and the question is not
asked again. The interface that starts next gets the newline key as the answer
left it ([the footer hint](#the-footer-hint)): `shift-enter` in a VS Code
build, `ctrl-j:restart-terminal` in Apple Terminal until it is reopened.

The answers are in `<state root>/terminal-setup/offer.json`, beside
`installed.json`, one entry per terminal: `apple-terminal`, and `vscode:<build>`
for each VS Code build (`vscode:code`, `vscode:cursor`, ...). An answer in Apple
Terminal does not answer for VS Code.

```json
{
  "schema": 1,
  "hosts": {
    "apple-terminal": { "answer": "yes", "asked": 1, "version": "0.18.2" },
    "vscode:cursor": { "answer": "never", "asked": 1, "version": "0.18.2" }
  }
}
```

`asked` counts how often the question was shown and `version` is the metacodes
that wrote the entry. The entry is written as `later` before the question is
shown, which is why closing the terminal counts as "Not now". A record that
cannot be read or written means no question.

Running the command yourself settles the question too. `/terminal-setup` or
`metacodes terminal-setup` records `yes` for the terminal it was run for,
whether it set it up or left it alone. `/terminal-setup restore` or
`--restore` records `never`, for the terminals it undid and, without
`--terminal`, for the one it ran in: you just undid it. A dry run records
nothing; for Apple Terminal and VS Code builds, `/terminal-setup status` ends
with a `Startup question:` line that says where that terminal stands.

To be asked again, run `metacodes terminal-setup --ask-again`: it deletes
`offer.json`, and with it every terminal's answer.

`METACODES_NO_TERMINAL_SETUP_OFFER` (any value) turns the question off and
changes nothing else: the footer hint and `/terminal-setup` work as before.

## Other terminals

Ctrl+J starts a new line as it is. For Shift+Enter, bind it in
the terminal's own settings to send `ESC CR` (often written
`\e\r` or `\u001b\r`). For Alacritty (`alacritty.toml`):

```toml
[[keyboard.bindings]]
key = "Return"
mods = "Shift"
chars = "\u001b\r"
```

Inside tmux, Shift+Enter reaches metacodes only when tmux forwards modified
keys: set `extended-keys on` (see [tmux](#tmux) below). metacodes reads both
forms tmux sends them in, its default `ESC [27;2;13~` and the CSI u form
`ESC [13;2u` of `extended-keys-format csi-u`. metacodes cannot see that
setting, so inside tmux the footer says `ctrl + j for newline` even when tmux
forwards the keys; `metacodes-tui` changes it to `shift + ⏎ for newline`
once a Shift+Enter arrives. Ctrl+J needs none of this: tmux passes it on as it
is.

## Turning the keyboard protocol off

Set `METACODES_NO_KEYBOARD_ENHANCEMENT` (to any value, even `0`, like the other
`METACODES_NO_*` switches) and metacodes turns on neither the Kitty keyboard
protocol (`ESC [ > 1 u`) nor xterm modifyOtherKeys (`ESC [ > 4 ; 2 m`), in any
terminal, and does not ask a terminal it does not recognize about them at
startup. Leaving, handing the terminal to `$EDITOR`, and being stopped and
continued (`kill -STOP`, then `kill -CONT`) then send nothing for them either.
Use it when keys come out garbled, or not at all, with the protocol on, as
they can in some terminals or behind a multiplexer that rewrites them.
Shift+Enter then submits in the terminals of the table's first two rows: press
Ctrl+J, end a line with `\` and press Enter, or bind Shift+Enter to `ESC CR` as
above. The footer says `ctrl + j for newline`, `/doctor` shows the protocol as
off and why, and `/terminal-setup` says the variable is set.

## The footer hint

The footer names the key that inserts a newline in this terminal. It says
`shift + ⏎ for newline` when Shift+Enter does: the
terminal speaks the keyboard protocol (outside tmux, see above); VS Code's `keybindings.json` holds the
binding (whoever added it), and so does that of every profile with shortcuts of
its own; or `/terminal-setup` mapped it in Apple Terminal, the Terminal running
now is not the one that was running at setup (setup records it even when run
from another terminal), and the mapping is still in one of the profiles it
changed.

Otherwise it says `ctrl + j for newline`, and `\ + ⏎ for newline` where Ctrl+J
cannot be counted on either: in a VS Code build on Windows or Linux without
the binding (inferred, not measured: VS Code binds Ctrl+J to its panel there),
in a VS Code window on another machine whatever system metacodes runs on
(whether Ctrl+J gets through is up to the machine that shows the window, which
cannot be seen from here), with `METACODES_NO_PROBE` set, without a state
directory, and in `metacodes-tui` started on its own, without `metacodes`.

`metacodes-tui` starts from that answer and only ever moves it to
`shift + ⏎`: once a Shift+Enter key arrives and, on Windows, from the start
in Windows Terminal outside VS Code and SSH; until the first message it shows
a line above the input box with the key and what would make Shift+Enter
work.

`metacodes terminal-setup --newline-state` prints the part of that answer the
terminal's settings give, as one word, and changes nothing. The keyboard
protocol is not in it: only a running session knows whether the terminal
answered. In Apple Terminal the answer comes from `plutil` reading Terminal's
settings, at every start. That read gets two seconds; when it takes longer it
is stopped, the answer is `ctrl-j`, and the first-start question is not asked.
`/terminal-setup` itself keeps its longer limit.

| Output | When |
| --- | --- |
| `shift-enter` | a Shift+Enter binding in the terminal's settings is in effect (the VS Code and Apple Terminal cases above) |
| `ctrl-j:setup-available`, `backslash:setup-available` | Apple Terminal or a local VS Code build without the binding: `/terminal-setup` adds it (`backslash` in a VS Code build on Windows or Linux) |
| `ctrl-j:restart-terminal` | Apple Terminal has the mapping, and the Terminal running now was running when it went in: quit it (⌘Q) and open it again |
| `backslash:vscode-remote` | a VS Code window on another machine: the binding belongs on the machine that shows the window, and so does the answer to whether Ctrl+J gets through, so the key is `backslash` on every system |
| `ctrl-j:tmux` | inside tmux, which forwards Shift+Enter only with `extended-keys on` |
| `ctrl-j` | any other terminal; Apple Terminal with the mapping but no record of setup, with a record that cannot be read, outside Terminal's process tree, or when its settings could not be read within two seconds |
| `backslash` | `METACODES_NO_PROBE` is set or there is no state directory: nothing is looked up |

`metacodes` works this out before starting the terminal interface (passing it
directly in-process for single-engine builds, or in `METACODES_TUI_NEWLINE` for
external handoff builds, replacing any previous value). The interface reads it
and, after `/terminal-setup` changes something, asks
`metacodes terminal-setup --newline-state` again.

## Selecting text with the mouse

The terminal interface (`metacodes-tui`) draws on the terminal's alternate
screen and keeps the conversation itself, so the terminal has no scrollback
of it. It reports the mouse unless `config.json` says `"mouse": false`,
`METACODES_NO_MOUSE` is set (to any value, even `0`) or it runs inside GNU
screen. The wheel scrolls the conversation a line per notch, and when the
left button is released after a drag, metacodes copies the text under the
drag through OSC 52 (and `pbcopy` in a local macOS session; in a local
Windows session the text also goes to the Windows clipboard). In a local
Linux session it sends OSC 52 and then hands the text to `wl-copy` when
`WAYLAND_DISPLAY` is set, then to `xclip -selection clipboard` and
`xsel --clipboard --input` when `DISPLAY` is set, stopping at the first that
succeeds; the prompt then says `✓ Copied 2,207 chars`. Over SSH it runs none
of them. PageUp and PageDown scroll the conversation a screen at a time, with
the mouse on or off.

While it reports the mouse, the terminal's own selection, with its own copy
and context menu, needs the key that makes the terminal skip mouse
reporting:

| Terminal | Select text while metacodes runs |
| --- | --- |
| iTerm2 | hold Option while dragging |
| Ghostty, kitty, WezTerm, Alacritty, Warp, Zed | hold Shift while dragging |
| VS Code, Cursor and other VS Code builds | Windows and Linux: hold Shift; macOS: hold Option, once `terminal.integrated.macOptionClickForcesSelection` is on (it is off by default) |
| Apple Terminal | Apple documents no key for it: turn mouse reporting off for the window with View › Allow Mouse Reporting (⌘R), and on again afterwards |
| tmux | the outer terminal's key above: tmux turns mouse reporting on in the outer terminal for metacodes whatever its `mouse` option says |

The copied text reaches the clipboard only when the terminal takes OSC 52:
Apple Terminal ignores it, iTerm2 takes it once Settings › General ›
Selection › Applications in terminal may access clipboard is on, and tmux
passes it on only with `set-clipboard on` (its default, `external`, keeps
what programs send). In a local macOS session `pbcopy` copies the text
anyway; over SSH OSC 52 is the only way. The prompt says which happened
and how many characters were copied, right-aligned above the input box:

| Prompt says | When |
| --- | --- |
| `✓ Copied 2,207 chars` (accent color) | `pbcopy` took the text (a local macOS session), or `metacodes-tui` put it in the Windows clipboard (a local Windows session: a mouse drag, or Ctrl+Y on a login link) |
| `✓ Sent 2,207 chars to the terminal's clipboard` (accent color) | OSC 52 was the only way: whether it arrived depends on the terminal |
| `! tmux did not pass it on: set-clipboard on` (warning color) | inside tmux, whose `set-clipboard` is not `on` (metacodes asks tmux once at start) |
| `! The system clipboard timed out; sent 2,207 chars to the terminal's clipboard` (warning color) | the system clipboard did not take the text within 2 seconds: `pbcopy`, `wl-copy`, `xclip` or `xsel` neither finished nor read it, or another Windows program kept the clipboard open. metacodes stops the helper with any processes it started, tries no further helper, and sends the text with OSC 52 instead |

The count is in characters, so `中文` counts as 2, and a single character
reads `1 char`. The monochrome theme writes `+` for `✓`, and without color
the text stays the same. A terminal too narrow for the whole notice gets a
shorter one on the same row: `✓ Sent 2,207 chars`, then `✓ 2,207 chars`
(`! tmux: set-clipboard on`, then `! set-clipboard on`; `! Copy timed out;
sent 2,207 chars`, then `! Copy timed out`), cut to the width as a last
resort.

### On Windows

On Windows the console reports the mouse, not escape sequences. While the
interface owns the console it turns the console's mouse input on
(`ENABLE_MOUSE_INPUT`) and QuickEdit off (`ENABLE_QUICK_EDIT_MODE`), and it
puts the input mode back as it was when it lends the console to an editor
and when it ends, however it ends. Windows Terminal, like every terminal
behind ConPTY, then reports the pointer moving with no button held as well;
metacodes ignores that. A right-click then reaches metacodes
instead of the console, so in a local session metacodes pastes for it: a
right-click outside a drag puts the text on the Windows clipboard into the
prompt as one paste, line breaks included. When Windows Terminal keeps its
default `Ctrl+V` binding, the terminal itself pastes and does not forward
`Ctrl+V` to metacodes, so it never pastes twice. When a local Windows
terminal passes `Ctrl+V` through instead (such as the classic console window
`conhost` or Windows Terminal without a `Ctrl+V` paste binding), metacodes
reads the Windows clipboard text and pastes it once, line breaks included.
`Ctrl+Shift+V` and `Ctrl+Alt+V` (`AltGr+V`) are not intercepted. Meanwhile:

| Console | Select and paste while metacodes runs |
| --- | --- |
| Windows Terminal | hold Shift while dragging to select with the terminal; a right-click goes to metacodes, which pastes, instead of doing what the terminal does with a right-click; default `Ctrl+V` and `Ctrl+Shift+V` are handled by the terminal, and if `Ctrl+V` is passed through metacodes pastes clipboard text once |
| The classic console window (`conhost`) | QuickEdit selection is off: select with Edit › Mark in the window menu (Alt+Space); right-click and `Ctrl+V` paste |

With `"mouse": false` or `METACODES_NO_MOUSE` the console keeps its input
mode: the terminal selects and pastes as it does at the shell, the wheel does
not scroll the conversation, and a local `Ctrl+V` forwarded to metacodes
still pastes clipboard text once. Over SSH neither a right-click nor `Ctrl+V`
pastes: the clipboard metacodes could read is the remote machine's.

## Multiplexers and remote sessions

### tmux

Recommended in `~/.tmux.conf`:

```tmux
set -g extended-keys on
set -as terminal-features 'xterm*:extkeys'
set -g set-clipboard on
set -as terminal-features 'xterm*:hyperlinks'
```

- `extended-keys on` lets Shift+Enter and the other modified keys through
  (see [Other terminals](#other-terminals)); the `extkeys` feature tells tmux
  that the outer terminal can send them, for a terminal tmux does not know.
- `set-clipboard on` lets drag-to-copy reach the outer terminal's clipboard.
- The `hyperlinks` feature keeps file references in replies clickable; tmux
  drops OSC 8 links without it.

metacodes turns the keyboard protocol on inside tmux without asking (tmux
would answer for itself, not for the terminal outside it).

### GNU screen

Add `altscreen on` to `~/.screenrc`: without it, leaving the transcript viewer
does not bring back what was on the screen.

- Inside screen metacodes requests no keyboard protocol, which screen does not
  forward, unless `TERM` names kitty or Ghostty. Shift+Enter therefore
  submits: end the line with `\` and press Enter.
- Mouse reporting and drag-to-copy stay off, even with `"mouse": true`:
  screen 4 does not forward the SGR mouse mode metacodes uses. Select text
  with the terminal as usual.
- screen 4 does not pass 24-bit colour on, so text drawn in it comes out in
  the default colour; screen 5 has `truecolor on`.
- Ctrl+A is screen's prefix: press Ctrl+A and then `a` to send Ctrl+A (start of
  line) to metacodes.

### Zellij

Inside Zellij metacodes requests the keyboard protocol only when `TERM` names
kitty or Ghostty; elsewhere Shift+Enter submits, so end the line with `\` and
press Enter. Zellij's default key bindings take Ctrl keys such as Ctrl+O and
Ctrl+T for its own modes; in locked mode (Ctrl+G) every key goes to
metacodes.

### mosh

mosh 1.4 and later pass OSC 52 copies and 24-bit colour on. mosh delivers
keys in bursts, so an Esc and an Enter pressed in quick succession can arrive
together and count as a newline (see the start of this page).

### SSH

`TERM_PROGRAM` does not travel over SSH, so on the remote side metacodes asks
the terminal about the keyboard protocol at startup instead of knowing it by
name; the question goes through SSH to the terminal you see. On a slow link
the answer can come after metacodes stopped waiting for it at startup
(120 ms); the protocol is turned on when it arrives, and until then
Shift+Enter submits and the footer says `ctrl + j for newline`. Drag-to-copy
reaches your clipboard only through OSC 52 (see above). If a terminal or
transport drops a bracketed-paste closing marker (`ESC[201~`), the input
parser flushes the buffered paste after 3 s of silence and breaks out
immediately on `Ctrl+C` or a new `ESC[200~` so later keys still reach the
prompt; a delayed paste chunk arriving after the timeout re-enters paste state
until `ESC[201~` or another 3 s of silence rather than submitting.

## Stopping it and dumb terminals

Ctrl+Z stops metacodes the way it stops other programs started from a shell:
metacodes first hands the terminal back (bracketed paste, the keyboard
protocol and mouse reporting off, the usual line editing back, and the
window title the terminal had before metacodes started), and `fg` brings it
back with its modes on again, its own title and its prompt drawn again. A
`kill -TSTP` from outside does the same. On Windows Ctrl+Z does nothing.

With `TERM=dumb`, as in Emacs's `M-x shell`, metacodes draws no interface: it
reads a line at a time behind a `> ` prompt, as when its input is a pipe, and
sends no cursor movements, window titles or terminal modes.

Before a session has a title the window title is `metacodes <dir>` (with `~`
for the home directory); once the session has a title it is
`<title> · metacodes`, matching the `/resume` picker and keeping the
` · metacodes` suffix when truncated. While working the title is prefixed with
`✳ `, and while waiting for input with `● `. At start metacodes saves the
title the terminal had (`CSI 22;0 t`) and puts it back on exit (`CSI 23;0 t`);
a terminal without a title stack is left with an empty title instead.

## How this was established

The Apple Terminal behaviour above was measured on macOS 15.7 (Intel) and
26.6 (Apple silicon) GitHub runners, driving Terminal.app with System Events
and reading the bytes the tty received (metacodes#386): Shift+Return sends `1b 0d`
with the mapping and `0d` without it; a key map holding only Shift+Return drops
F5 (`ESC [15~`), Shift+Right (`ESC [1;2C`) and Option+Left (`ESC b`); a running
Terminal keeps the old mapping in old and new windows until it is reopened, and
quitting it does not write its profiles back over the change. The same runs
took the metacodes binary through the whole flow inside Terminal: setup, the
same Terminal still sending `0d`, the reopened one sending `1b 0d` with F5,
Shift+Right and Option+Left unchanged, a two-line prompt from Shift+Return
under the `shift + ⏎` footer, and restore leaving the profile as it was before.
zsh binds `ESC CR` to `self-insert-unmeta`; bash leaves it unbound. The macOS
CI suite runs the edit, the backup and the restore with the real `plutil` and
`defaults` against a temporary settings domain
(`apps/cli/src/app/terminal_setup/apple_terminal.zig`, `setup.zig`). The VS Code side was
driven the same way on Windows (VS Code 1.105, a separate instance with its own
user data): Shift+Enter reached a console program as `0d` before setup and as
`1b 0d` after, without a restart; a window opened with `--profile` (a profile
with its own shortcuts) still sent `0d` with the entry only in the Default
profile's file. The key spelling rules come from VS Code's own keybinding
parser (in the 1.105 bundle): modifiers first, `+` or `-` between, so
`shift-enter` counts and `enter+shift` names no key.

### Reaching a Terminal that is already running

Whether the mapping can reach a running Terminal, so that nobody has to quit
it, is measured by `scripts/apple_terminal_keys.py`, which keeps the method
above in the repository. It opens Terminal windows that record the bytes their
tty receives, presses the keys with System Events (`--keys manual` asks you to
press them instead), and sends its AppleScript from a window inside Terminal,
which is where metacodes would send it from. System Events presses a key only
after it has seen that Terminal is the frontmost application and the probe
window its front window; otherwise the key is not sent and the run ends. That
needs the Accessibility permission (System Settings › Privacy & Security) for
the application the script was started from.

```sh
python3 scripts/apple_terminal_keys.py probe --out <dir>
python3 scripts/apple_terminal_keys.py reload-experiment --real-terminal --out <dir>
python3 scripts/apple_terminal_keys.py restore --out <dir>
python3 scripts/apple_terminal_keys.py table <dir>/results.json
```

`probe` prints what Shift+Return, Return and other keys send in a new window,
for checking any later change to the settings. `reload-experiment` tries three
ways to get Shift+Return into a running Terminal, then puts the settings back
and compares them with the backup it took first:

1. write the profile with the mapping to a `.terminal` file and `open` it, so
   Terminal imports it and opens a window with it;
2. then point the tab that was already open at the imported profile
   (`set current settings of <tab> to settings set "<name>"`) and, with
   `--set-default`, make that profile the default and startup profile for as
   long as it takes to open a window;
3. as the control, add the mapping with `defaults import`, as
   `/terminal-setup` does, and point the tab at the profile of that name.

It works on a temporary copy of the default profile (`metacodes-key-probe-…`)
and leaves the profiles you have alone; `--base default` tests the default
profile itself and is meant for a machine that is thrown away afterwards.
While a run is going, do not change or remove an existing Terminal profile
yourself: Terminal can write its profiles back to the saved settings when one
changes (see "Terminal saves its own copy over an outside change" below), and
the undo then puts the saved copy from before the run back, which drops your
change to it or brings back a profile you removed. A profile you add is kept.
Ctrl+C and SIGTERM end a run through the same undo. The undo deletes only
the profiles the run brought in: the names it wrote down before each import,
names with its prefix, and the numbered copies Terminal made of those
(`Homebrew 1`). The default and startup selection is set back only while it
points at one of them. Any other new profile or selection, such as one you
made meanwhile, is left as it is and listed in the results. `restore` does
the same for a run that was killed; it closes no windows. A run closes a window only when
every tab in it is one it opened: with "Prefer tabs when opening documents"
set to Always (System Settings › Desktop & Dock) its tabs join one of your
windows, and they are then left open and listed. `--restart-terminal` asks
Terminal to quit by AppleScript; no key is sent to make it. The
`Apple Terminal key probe` workflow
(`.github/workflows/apple-terminal-keys.yml`, started by hand) runs `probe` and
both forms of the experiment on GitHub's macOS 15 and macOS 26 runners and
reopens Terminal at the end to see what it kept. Its `runners` input takes
`macos-15`, `macos-26` or `both`.

Four more commands run only on a GitHub macOS runner (they refuse anywhere
else, because they reset Terminal's automation grant or read and drive
Terminal on the machine they run on). `fresh-probe` reads the saved settings
and the profiles that ship inside Terminal.app before anything changes them.
`tcc-probe` resets Terminal's Apple events grant and times the first AppleScript
sent from inside Terminal, with a 5 second limit. It refuses to run while
Terminal is already open, so the dialogs it sees are its own, and it records the
output directories that were there before it ran (`siblings_at_start`); the
workflow runs it before any other probe opens Terminal. `focus-probe` sends its
AppleScript from inside Terminal, gives up after about 15 seconds per call when
no answer comes back, and sends keys while Terminal opens an imported profile to
report which window got them. Its description file and windows are removed
even when its first call is refused.
A `closed` answer from AppleScript's `close window` does not prove that the window
is gone: a window whose shell is still running a process stays open behind a
confirmation sheet, and the answer is still `closed` (seen on the runner). After
the import window is closed, read Terminal's tab list again to check that the tab
is gone; the probes take the list as the check, not the answer.

`product-check` runs `metacodes terminal-setup` in a Terminal tab, with its
state under the output directory (`--state-dir`), and checks the result; with
`--reopen` it quits and reopens Terminal before the undo. It reports `not wired`
and changes nothing when the binary's `terminal-setup --dry-run` does not print
its profile-copy line, and exits 1 when a check fails.

"Current tab" and "New window" are the bytes Shift+Return sent right after the
step, without reopening Terminal: `1b 0d` is the newline, `0d` a plain Return.
The rows for macOS 15 and 26 come from one run of the workflow on GitHub's
Apple silicon runners (run 48596716609, at `1ae26db4`): macOS 15.8.2 with
Terminal 2.14 (455.1), whose default profile is Basic, and macOS 26.7.2 with
Terminal 2.15 (470.2), whose default profile is Clear Dark. They show the run
on the default profile itself (`--base default`); the run on a temporary copy
gave the same in every cell except the name, the timing and route 3's undo
cell. That cell says the mapping went with the temporary profile, which the
undo deleted. The default-profile run's cell says the mapping was gone from the
saved settings once Terminal saved its profiles, and that its undo ran no
`defaults import`, because the saved settings already matched the start. Its
name was `metacodes-key-probe-… 1`, and the AppleScript answers took 0.1 s and
0.5 s.

| macOS | Route | Current tab | New window | Authorization prompt | Colours and font | Name given | Undo |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 15.8.2 (arm64, GitHub runner) | 1. `open` an exported profile with the mapping | `0d` | `1b 0d` | none: `open` only, no dialog | kept | `Basic 1` | `delete settings set` removed it; saved profiles as before; same after reopening Terminal |
| 15.8.2 (arm64, GitHub runner) | 2. then switch the tab to it by AppleScript, make it default and startup | `1b 0d` | `1b 0d` | none from inside Terminal (answered in 0.1 s) | kept | n/a | `delete settings set` removed it; default and startup set back; saved profiles as before; same after reopening Terminal |
| 15.8.2 (arm64, GitHub runner) | 3. `defaults import`, then point the tab at the same profile by AppleScript | `0d` | `0d` | none from inside Terminal (answered in 0.1 s) | kept | n/a | the mapping was gone from the saved settings once Terminal saved its profiles (see below); undo ran no `defaults import`, because the saved settings already matched the start; saved profiles as before; same after reopening Terminal |
| 26.7.2 (arm64, GitHub runner) | 1. `open` an exported profile with the mapping | `0d` | `1b 0d` | none: `open` only, no dialog | kept | `Clear Dark 1` | `delete settings set` removed it; saved profiles as before; same after reopening Terminal |
| 26.7.2 (arm64, GitHub runner) | 2. then switch the tab to it by AppleScript, make it default and startup | `1b 0d` | `1b 0d` | none from inside Terminal (answered in 0.4 s) | kept | n/a | `delete settings set` removed it; default and startup set back; saved profiles as before; same after reopening Terminal |
| 26.7.2 (arm64, GitHub runner) | 3. `defaults import`, then point the tab at the same profile by AppleScript | `0d` | `0d` | none from inside Terminal (answered in 0.4 s) | kept | n/a | the mapping was gone from the saved settings once Terminal saved its profiles (see below); undo ran no `defaults import`, because the saved settings already matched the start; saved profiles as before; same after reopening Terminal |
| 27.3 (arm64) | 1. `open` an exported profile with the mapping | to be measured: needs the Accessibility permission or `--keys manual` | | | | | |
| 27.3 (arm64) | 2. then switch the tab to it by AppleScript, make it default and startup | to be measured: needs the Accessibility permission or `--keys manual` | | | | | |
| 27.3 (arm64) | 3. `defaults import`, then point the tab at the same profile by AppleScript | to be measured: needs the Accessibility permission or `--keys manual` | | | | | |

What the two systems agree on:

- **Route 2 reaches a running Terminal.** The tab that was already open sent
  `1b 0d` as soon as AppleScript pointed it at the imported profile, and with
  that profile as the default and startup profile a new window sent `1b 0d`
  too. Return, F5, Shift+Right and Option+Left sent the same in that tab as
  in an untouched Terminal (`0d`, `1b 5b 31 35 7e`, `1b 5b 31 3b 32 43`,
  `1b 62`). Only the tab the script points at changes; other open tabs were
  not part of the run.
- **Route 1 alone does not.** Only the window Terminal opens for the imported
  profile sent `1b 0d`. The tab that was already open still sent `0d`, and
  the import left the default and startup profile as they were.
- **Route 3 does not.** After `defaults import` the saved profile held the
  mapping, and the tab still sent `0d`: before and after AppleScript pointed
  it at the profile of that name, and in a new window. A running Terminal
  does not read its saved settings again.
- **Import.** Terminal kept the profile that was there and named the import
  after it with a number (`Basic 1`, `Clear Dark 1`). The imported profile's
  saved settings equalled the exported ones apart from the name and the key
  map, and its colours, font name and font size read the same through
  AppleScript. No dialog appeared.
- **Undo.** `delete settings set` took the imported profile out of Terminal
  and out of the saved settings at once, the default and startup profile set
  back by AppleScript stayed set back, and the saved profiles equalled the
  backup, also after Terminal was quit and reopened.
- **Terminal saves its own copy over an outside change.** In the run on the
  default profile, route 3 had put the mapping into the default profile with
  `defaults import`. After the script closed its windows and deleted the
  imported profile by AppleScript, the saved default profile no longer held
  the mapping, though the script had not touched the saved settings again:
  Terminal had written its profiles back. A change in Terminal's Settings
  window was not tried.

What these results rest on:

- **Automation grants on the runners.** The workflow lists them before and
  after the run (`grants-before.txt`, `grants-after.txt`,
  `system-grants-before.txt` in the artifact); the two images are alike and
  the run changed nothing. The user's grants hold Accessibility for
  `/bin/bash`, `/usr/bin/osascript` and Terminal, and Apple events to System
  Events for the same three: that is what lets the script press keys there.
  There is no grant for Terminal to control Terminal, before or after, so
  the AppleScript sent from inside Terminal ran without one and recorded
  none. The system's grants do hold an Apple events entry for Terminal that
  names no target, so the runners do not prove that a Mac without it shows no
  prompt; the 27.3 machine below gave the same answer, and its grants could
  not be read.
- **AppleScript from outside Terminal was not measured.** The images grant
  control of Terminal to their own agents, so what the script sent from
  outside (asking Terminal to quit) says nothing about a prompt when
  metacodes runs in another terminal.
- **The runners are not a user's Mac.** A new account with Terminal's stock
  profiles and nothing else open; Basic stores only a font, Clear Dark
  colours and a font too. No profile with a key map, background image or
  window group of its own, every probe window a window of its own (no
  "Prefer tabs when opening documents"), and keys from System Events instead
  of a keyboard. What Terminal kept was checked across one quit and reopen,
  minutes later.

On macOS 27.3 (Terminal 2.15, 489.11) one thing is measured so far:
AppleScript sent to Terminal from a window inside Terminal, listing the
profiles and closing a window, ran at once and without an authorization
prompt (0.45 s, nobody at the machine). The keys were not pressed there: the
application the script was started from had no Accessibility permission, and
System Events refused (error -1719).

**Decision:** `/terminal-setup` intentionally stays on `defaults import` plus a
restart rather than automating Terminal.app with AppleScript and profile copies
(matching industry practice and avoiding Automation permission prompts,
duplicated profiles, and window-management fragility). The setup and restore
messages warn users to quit Terminal (⌘Q) before changing Terminal's settings
or profiles, and `scripts/apple_terminal_keys.py` remains as a standalone
reference probe.
