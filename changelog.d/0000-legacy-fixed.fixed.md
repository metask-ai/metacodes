- **Empty path environment variables are now treated as unset instead of
  falling back to `/` or an invalid configuration:** `METACODES_LEDGER_DIR=""`
  no longer resolves the billing or sealed ledger to `/metask.ndjson` or
  `/sealed.ndjson` — it falls back to `<state_root>/ledger/`. Empty values for
  `METACODES_LEAN_KERNEL_PATH`, `METACODES_FORMAL_TELEMETRY_PATH`, `RG_BIN`
  and `PATH` are likewise treated as unset and read as UTF-16 on Windows
  through `platform.paths`. On Windows, the Lean kernel SHA256 and timeout
  variables are read from the same environment block as the path variables.
  `METACODES_LEAN_KERNEL_PATH` replaces `METACODES_FORMAL_KERNEL_PATH` and
  `METACODES_PROJECT_KERNEL_PATH` in this release, and the retired variables
  are no longer read: one with a value is ignored with a one-time
  `warning: ignoring legacy env <name>; use METACODES_LEAN_KERNEL_*`, and
  `metacodes doctor` reports it (see Changed)
  ([#1603](https://github.com/metask-ai/metacodes/issues/1603)).
- **An escape character in a paste no longer reaches the draft or the
  model in `metacodes-tui`:** a paste holding `ESC CR` showed two lines but
  kept the escape in the text, so the draft read `first\x1b\nsecond` and
  the model received the escape. `ESC CR` is now one line break, as in the
  built-in Zig interface, for a bracketed paste, a paste that arrives as key
  presses on Windows, and text typed or pasted while `metacodes-tui` starts.
  In a bracketed paste and in startup text a complete colour code or title
  sequence is dropped whole and any other escape character on its own. On
  Windows, where an escape usually arrives as the Esc key, only the escape
  itself is dropped, so the rest of such a sequence (`[31m`) stays in the
  draft.
- **`metacodes-tui` writes Windows paths with backslashes only in `/mcp`
  and `/teamwork` messages:** on Windows `/mcp` showed a server's log as
  `C:\Users\me\.metacodes\logs/mcp\files.log` and the file to approve a
  project server in as `C:\Users\me\.metacodes/config.json`, and a
  rejected or cancelled `/teamwork` named its spend record as
  `...\.metacodes/teamwork/<run>/budget.jsonl`. These paths now use `\`
  throughout, as do the Skill folders the TUI asks the kernel to read.
- **The startup suggestion keeps the whole file name of a path git put in
  quotes on Windows:** git writes a name with an unusual character in
  quotes with escapes such as `\033`, and when the suggestion had to be
  shortened `metacodes-tui` on Windows cut the name at the backslash of the
  escape, so `"notes/a\033b.zig"` became `"033b.zig"`. It now cuts only at
  the `/` git puts between folders, on every platform.
- **A row of `metacodes-tui` that reaches the last column keeps its last
  character:** a row holding CJK text, `⏎`, `⏺` or another non-ASCII
  sign is rewritten whole and then had the rest of its line erased. When
  the row reached the right edge, that erase took the character in the
  last column on terminals that keep the cursor there, which includes
  every Windows console (through ConPTY) and xterm-style terminals: the
  setup notice `ctrl + j for newline · /terminal-setup makes shift + ⏎
  work here` at 100 columns ended in `work her`, and a reply line ending in
  a wide character lost that character. The erase is now left out when
  the row already fills the line.
- **A paste that ends in a line break no longer sends the draft on
  Windows:** Windows delivers a paste to `metacodes-tui` as key presses,
  so the line breaks arrive as Enter. When the paste reached the TUI with
  a short pause inside it, the Enter after its last line sent the draft.
  An Enter within a paste now always adds a line, and so does the Enter
  after a paste too long to have been typed. An Enter you type still
  sends the message, and so does an Enter right after a short one-line
  burst such as an input-method commit.
- **Large pastes fold into `[Pasted text #N +M lines]` on Windows too:**
  a paste of more than three lines or 1600 bytes that arrives as key
  presses, as every paste does on Windows, is now stored under the state
  directory's `pastes/` and shown as one placeholder, as a bracketed paste
  is on macOS and Linux, with the same limits; the model still receives
  the whole text. Its last line break stays inside the paste, so the
  placeholder is never split and nothing is sent.
- **A hook's time limit now starts when its command starts, not when its
  shell is launched:** on Windows the hook runs in PowerShell, whose start can
  take several seconds on a busy machine, and that time counted against the
  hook's 5 s limit. A hook that should have blocked a call with `exit 2` could
  be stopped before it ran. The time before the shell starts the command now
  counts only against the shared time of the call's hooks.
- **A stored Metask sign-in without a cached model list fetches the gateway
  listing instead of asking you to sign in again:** when `oauth/metask.json`
  exists with no cached listing under `cache/models/` (for example after
  upgrading from a release before 0.18.2), the stored-session model chooser now
  fetches the model list from the gateway once in the background (renewing an
  expired access token when needed), saves it to `cache/models/`, and proceeds,
  instead of failing with `"no model list is kept for the stored Metask
  sign-in; sign in again"`. The fetch can be cancelled with `Esc` and reports
  the fetch error if it fails
  ([#1620](https://github.com/metask-ai/metacodes/issues/1620),
  [#1624](https://github.com/metask-ai/metacodes/issues/1624)).
- **`metacodes-tui` no longer defaults `/login` to "Keep this sign-in" or
  prints "Sign in to Metask: /login" when a Metask sign-in has no model chosen
  yet:** in that state (`MetaskModelUnchosen`, when no default DeepSeek model
  or model list is available at start), `/login` opens with "Choose a model"
  selected instead of "Keep this sign-in", and Enter opens the stored-session
  model chooser. The unbound reminder, banner/status line, and refusal text
  direct the user to `/model` instead of asking them to sign in again. Once a
  model is chosen, `/login` keeps "Keep this sign-in" selected as before
  ([#1620](https://github.com/metask-ai/metacodes/issues/1620)).

- **`install.sh` no longer installs into `/.local` when `HOME` is empty, and
  no longer stops with `HOME: unbound variable` when it is unset:** an empty
  `HOME` made the default prefix `/.local/opt/metacodes` and the launcher
  directory `/.local/bin`, and an unset one ended the script before it read
  its options. Without `HOME` it now says so and stops before installing,
  unless `--prefix` and `--link` (or `--no-link`) name both directories, and
  then installs or uninstalls there.
- **`/resume` lists a session by the first line you typed, not by the
  context the kernel added before it:** a session run through the kernel, a
  chat or a Skill, was listed as `<system-reminder> The host application
  provided the following context…`, because the date the kernel sends with
  the first message is stored ahead of what you typed. The title now skips
  that context and the notes the runtime adds itself, and a Skill call is
  titled as you typed it, such as `/release-notes v1.2`. Sessions saved
  before this fix are listed by the corrected title too: the list reads it
  from the start of the saved conversation and leaves `meta.json` as it is.
  This is not an ABI change: the `title` field keeps its place and type.

- **`metacodes -p` exits 1 when an evaluation budget stops the run:** with an
  evaluation host's metadata (`METACODES_EVAL_METADATA_FD`), a run whose
  budget cannot cover another model request used to exit 0 with nothing on
  stderr. It now exits 1 and says on stderr
  `error: stopped (budget): the evaluation budget cannot cover another model request, so the run ended before it finished.`
  A run without an evaluation budget exits as before.
- **`metacodes-tui` on Windows no longer drops symbols such as ★ that are
  typed or pasted:** the Windows console delivers a character that is not on
  the keyboard layout as an Alt code, which the TUI took for a released key
  and ignored, so pasting `a★b` gave `ab`.
- **Ctrl+Backspace deletes a word in `metacodes-tui` on macOS and Linux:**
  xterm, GNOME Terminal, kitty, Ghostty, WezTerm, Windows Terminal (in WSL or
  over SSH) and tmux send Ctrl+Backspace as the byte Ctrl+H sends, and the
  input box deleted one character for it. That byte now deletes a word, as
  Alt+Backspace and Ctrl+W do, in the input box and in the `/model` filter.
  In a terminal whose Backspace key itself sends that byte (`stty erase ^H`)
  it stays a plain Backspace, and there it now also deletes in reverse
  search (Ctrl+R), the sign-in fields, the skill and dialog filters, where it
  did nothing before. Ctrl+H sent through the Kitty keyboard protocol still
  deletes one character.
- **Copying in `metacodes-tui` on a Linux desktop puts the text on the
  clipboard even when the terminal ignores OSC 52:** after OSC 52 the TUI now
  tries `wl-copy` (when `WAYLAND_DISPLAY` is set), then `xclip -selection
  clipboard` and `xsel --clipboard --input` (when `DISPLAY` is set), and says
  `✓ Copied <n> chars` when one of them took it. Over SSH it runs none of
  them ([doc/TERMINAL_SETUP.md](doc/TERMINAL_SETUP.md#the-default-interface)).
- **Ctrl+Z gives the shell its window title back:** while `metacodes-tui` is
  stopped the terminal shows the title it had before metacodes started, and
  `fg` puts metacodes's own title back. A `kill -TSTP` from outside does the
  same, and so does a crash. `METACODES_NO_TERMINAL_TITLE` still keeps every
  title sequence off.
- **Ctrl+G opens the editor on systems without `/bin/sh`:** `metacodes-tui`
  runs `$VISUAL`/`$EDITOR` through `/bin/sh -c`, and now through the `sh`
  found on `PATH` when `/bin/sh` does not exist (some minimal containers and
  NixOS setups), instead of failing.
- **A Messages address ending in `/v1` no longer sends requests to
  `/v1/v1/messages`:** `--base-url` on an Anthropic Messages channel (a
  built-in one such as `--provider deepseek --channel anthropic`, or Metask's),
  and a `base_url` written by hand into `config.json` for an
  `anthropic_messages` channel, drop the extra `/v1` before `/v1/messages`, as
  `metacodes providers add` already stored it. This holds in `metacodes -p`,
  the Rust TUI and AgentCore's offers alike.
- **`metacodes-tui` takes Ctrl+I as Tab in terminals that report keys with
  the Kitty keyboard protocol or xterm's modified-key form:** there Ctrl+I
  arrives as `CSI 105;5u` or `CSI 27;5;105~` and did nothing, so `@R` with
  the file menu open stayed `@R` where Tab completes it to `@README.md`. It
  now does everything Tab does, as the built-in Zig interface did. Plain `i`
  and `i` with Alt, Shift or a second modifier keep their current behavior.
- **A Tab inside a paste that arrives without bracketed-paste markers stays
  in the text in `metacodes-tui`:** pasting `col1<Tab>col2` into a terminal
  that delivers a paste as keys sent `col1col2`, because the Tab was taken
  for completion. It is now kept and sent as written, as with a bracketed
  paste. A Tab typed on its own still completes.
- **File links in `metacodes-tui` name the host in an SSH session on
  Windows too:** over SSH a path in a reply became a `file://` link with no
  host on Windows, so a terminal on another machine opened its own file of
  that name; the link now carries the computer's DNS host name, as it does on
  macOS and Linux.
- **A Skill call reads as the line you typed when `metacodes-tui` shows the
  conversation again:** after `/alpha-skill one two`, Ctrl+O and `/resume`
  or `--resume` showed the call as its `metask.skill-invocation/v1` JSON
  record followed by the Skill's body as a second message. They now show
  `/alpha-skill one two`, as the built-in Zig interface did, and the Skill's
  body stays hidden.
- **`metacodes-tui` no longer runs another `/goal run` turn while a scheduled
  wakeup is pending:** when a turn ended with a wakeup scheduled (the model
  asked to be woken later), the loop started its next continuation at once
  instead of waiting, as the built-in Zig interface did. The loop now says
  `[loop continuation waits for the scheduled wakeup]`, keeps its remaining
  count, and continues after the wakeup's own turn ends.
- **`metacodes-tui` stays responsive while a fast reply streams:** when a
  model sent its reply in chunks less than about 9 ms apart, keys typed
  during the reply did not appear and the spinner stopped until the reply
  paused, and on a long reply the screen could stop at one frame, with Esc
  doing nothing, until the reply ended. Typed keys now show up, the screen
  keeps drawing new lines and Esc stops the reply. A long reply printed in
  line mode (piped input or `TERM=dumb`) no longer slows down as it grows.

- **`metacodes-tui` keeps the order of an ASCII character followed at once by
  Chinese or other non-ASCII text:** in a fast stream of key events, such as
  an input method committing several characters or a terminal that delivers
  a paste as keys, `/你好` used to land in the prompt as `你好/` and `a你好` as
  `你好a`, and Enter sent the reordered text. The held first ASCII character
  is now placed before the non-ASCII character that follows it. A fast
  multi-line paste whose lines are Chinese no longer submits part of itself:
  the Enter that ended a line could arrive after the paste had already been
  flushed and send the lines before it to the model.
- **`/init` asks for a CLAUDE.md written for metacodes:** the instructions
  `/init` gives the model named another product as the reader of the file and
  in the header it puts at the top of the file. They now name metacodes, in
  `metacodes-tui`, the built-in interface, `metacodes --web` and
  `metacodes serve`.
- **`/memory` in `metacodes-tui` lists the instruction files the session
  loads:** it used to list only `CLAUDE.md` and `CLAUDE.local.md` in the
  working directory and `~/.claude/CLAUDE.md`, and marked `CLAUDE.md` as new
  in a project that keeps its instructions in `AGENTS.md`. It now lists every
  file the session reads, in the order it reads them: `~/.claude/CLAUDE.md`
  and `AGENTS.md` in the state directory, then `CLAUDE.md`,
  `.claude/CLAUDE.md`, `AGENTS.md` and `.metacodes/AGENTS.md` in each
  directory from the root down to the working directory, then
  `CLAUDE.local.md` in each of them. `/memory edit project` and
  `/memory edit user` open the file that is there, such as `AGENTS.md`, and
  create `CLAUDE.md` only when there is none.
- **`metacodes-tui` takes Ctrl+[ as Esc in terminals that report keys
  with the Kitty keyboard protocol or xterm's modified-key form:** in such a
  terminal Ctrl+[ arrives as `CSI 91;5u` or `CSI 27;5;91~` and did nothing,
  so it neither cleared the prompt, stopped a reply nor closed a menu or
  dialog. It now does everything Esc does, as the built-in Zig interface
  did. Plain `[` and `[` with Shift, Alt or a second modifier keep their
  current behavior.
- **A session resumed in `metacodes-tui` shows its shell commands and
  thinking:** `--resume <id>` and `/resume <id>` replayed a recorded `!cmd`
  as `[shell] $ <cmd>` followed by its raw `metacodes.bash-result.v2` JSON
  and left out the model's thinking. A `!cmd` now shows as `❯ !<cmd>` with
  its output under it, and thinking as a dim `✻ Thought`. `--resume` also
  writes the conversation under the startup notices instead of above them
  and ends it with `Resumed session (<n> messages). Continue by sending a
  message.`, as `/resume` does.
- **A slash command followed by a line break runs as that command in
  `metacodes-tui`:** the command name ends at any space, tab or line break,
  so `/status` with `extra` on the next line answers `/status takes no
  arguments` and `/bug` with a description on the next line files it,
  instead of going to the model as a message.
- **`metacodes-tui` without the full screen (piped input or `TERM=dumb`)**
  prints `Goodbye!` once on `/exit` instead of twice, and `/model` without a
  model id or with a name that matches no model, `/login`, `/transcript` and
  `/memory edit <slot>` say what to use instead (`/model use <model-id>` or
  `--model`, `metacodes login`, the file's path) instead of printing nothing.
  `/teamwork <request>` points to a full-screen terminal or `metacodes
  --preview teamwork run --request-file <file> --approve` instead of
  starting a run it cannot finish, and a `/teamwork` proposal waiting for
  approval is rejected with a note.
- **Shell output in `metacodes-tui` no longer carries terminal control
  sequences:** the output of a `!cmd`, live or replayed from a resumed
  session, shows escape sequences, `\r` and other control characters as `�`
  as tool output does, so an OSC 52 sequence in it cannot reach the
  terminal. A `!cmd` you interrupted shows `Interrupted`, and one moved to
  the background after 15 seconds shows its output so far and the job it
  still runs as, live and on resume. A message of yours that merely starts
  with `[shell] $ ` replays as you typed it.
- **On Windows, an install or update that drops the AgentCore SDK keeps it in place while a program has its DLL loaded.** A loaded `metask_agentcore.dll` or executable from `<prefix>\sdk\agentcore` now counts as in use, and the SDK is kept with the reason in the `--verbose` output. Previously the SDK was moved to `<prefix>\sdk\.agentcore-removing` and left there, so the program could no longer load files from the original folder. If removing the SDK fails part way on any platform, what is left now goes back to `<prefix>/sdk/agentcore` and the output names the file that could not be removed.
- **Copying text in the Rust TUI on Windows and macOS no longer makes the terminal ask about its clipboard:** when the system clipboard takes the copy, the TUI no longer also sends the terminal an OSC 52 clipboard write, which a terminal can answer with a warning such as "A terminal program tried to write to your clipboard". Over SSH, or when the system clipboard refuses the copy, the TUI still sends the text through the terminal as before.
- **Escape sequences in command output or Skill metadata no longer reach the terminal from the Rust TUI:** the conversation the full-screen TUI prints when it exits, line mode (piped input or `TERM=dumb`) with its `/help` and `/skills` reports, and the notes of `METACODES_ANSWERS` print control characters as `�`, the way tool cards already show them. Before, a command's output, an answer or a Skill description could write to the clipboard, retitle the window or recolor the terminal there; the full-screen view itself already dropped them.
- **`--openai-protocol` and `METACODES_OPENAI_PROTOCOL` now choose the endpoint
  as well as the request format in `metacodes -p` and the built-in
  interface:** `--provider openai --model gpt-4o --openai-protocol chat` used
  to send a Chat Completions request to `/v1/responses`, and a provider that
  lists only Chat Completions got a Responses request on `/chat/completions`
  under `--openai-protocol responses`. An OpenAI-wire route now moves between
  `/chat/completions` and `/responses` with the chosen protocol, as
  `metacodes-tui` does; Metask keeps its own Chat Completions rule.
- **`metacodes-tui` no longer takes an arrow key split in transit for Esc:**
  when the ESC of an arrow key reached the terminal reader apart from the rest
  of the sequence, for example around a window resize or over a slow link,
  Ctrl+R search ended and the transcript viewer closed, and `[A` was typed
  into the prompt. On macOS and Linux a lone ESC now waits up to 100 ms for
  the rest of its sequence: `[` or `O` arriving in that time continues the
  sequence, and anything else, such as Enter, `y` or another Esc, is read
  after a separate Esc key, so Esc then Enter in a permission box still
  denies. A lone Esc acts after 100 ms.
- **An in-process teammate runs on the session's current route, with its
  request settings and `WebSearch`:** a teammate is built when it is spawned
  from the route Task sub-agents use, so it sends `--temperature`, `--top-p`
  and the other request settings, the model listing's `max_tokens`, and the
  current endpoint, key and model. A teammate spawned after a `/model` route
  switch goes to the new route (it went to the route the team was created
  on), while one already running stays on its route and keeps renewing its
  sign-in token. On an OpenAI-protocol route whose provider also serves the
  model over Anthropic Messages, a teammate now has `WebSearch` and searches
  through that endpoint, as the main session and sub-agents do (#1580,
  #1582).
- **The Rust TUI stops the startup `git` when it exits:** the `git log` that finds the file for the startup suggestion was not stopped when `metacodes` exited: a `git` that was still running then (a cold Xcode shim, a repository on a stalled network disk) went on running, with anything it had started. It now runs in its own process group (a job object on Windows), is left to finish while the TUI runs instead of being killed after 10 seconds, and the whole group is stopped when the TUI exits or is interrupted while it starts.
- **The first key at the prompt after a reply is no longer lost when the agent list was open:** an agent list opened with `↓` during a reply, or an agent's output opened from it, stayed open after the reply ended and swallowed the first letter typed at the next prompt. The list or the output, and the `?` shortcuts panel opened during the reply, now close when the reply ends.
- **A pasted text whose lines end in a carriage return is counted and stored by lines in the Rust TUI:** many terminals send a pasted line break as CR. An 80-line paste with CR line ends was put into the prompt line by line instead of as one `[Pasted text #1 +79 lines]` placeholder, and a long one became `[Pasted text #1 +0 lines]` and reached the model with CR in place of line breaks. CR LF and a lone CR in a bracketed paste are now line feeds before the paste is counted and stored, as for typed text.

- **`metacodes-tui` follows a Metask model to Chat Completions and says
  so:** every kernel notification is now shown in the transcript as it
  arrives, the notice AgentCore gives when it moves a session refused with
  `unsupported_endpoint` to Chat Completions (#1571) included. After a turn
  that brought a notification, the TUI reads the offer list again; when it
  offers the session's Metask model on Chat Completions only, the TUI binds
  that route itself and adds its own line, `Switched <model> to Chat
  Completions: the Metask gateway now offers it only there.`, once per
  switch. `/status` shows the new endpoint, and a new session, a renewed
  sign-in and the return from a model or effort chosen for one turn no
  longer send the model back to `/v1/messages`. A switch that fails keeps
  the current route, says so, and is tried again before the next turn. Line
  mode (a pipe, `TERM=dumb`) prints the switch line at the end of the turn
  too. A control character in a kernel notification or warning (a
  `PushNotification` message, say) is shown as `U+FFFD` instead of reaching
  the terminal.
