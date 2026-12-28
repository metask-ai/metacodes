- **A question the model asks is shown whole in the TUI:** the question, its
  options, the typed answer and the notes wrap at the width of the terminal,
  and continued rows line up with the text above them. Beside a preview the
  options wrap in their own column. When the dialog is taller than the screen,
  the selected option and the keys stay visible, `↑ n more` and `↓ n more`
  count the options that are not shown, and a question that is cut ends in `…`.
- **Chinese and Japanese text is no longer cut at its first space** in the
  TUI's lists and dialogs, such as a session title in `/resume`: it fills its
  column. A paragraph without spaces wraps instead of running off the screen,
  a word wider than the screen is shown to its end, and a wrapped row no longer
  starts with a comma, a full stop or a closing bracket.
- **`/skills` without a full-screen terminal and the note about a command held
  until the reply ends measure text in columns:** a Chinese description keeps
  48 characters instead of 32, and a held Chinese command takes no more room
  than an English one.
