from tty_driver import run, submit
from asserts import TTYAssert


def _menu(raw):
    a = TTYAssert(raw)
    bottom = a.box_bottom_row()
    footer = a.footer_row()
    if bottom is None or footer is None:
        a._fail("the input box or its footer is missing")
    rows = [a.final.line_text(r) for r in range(bottom + 1, footer)]
    return a, "\n".join(row for row in rows if row.strip())


def test_hidden_commands_are_listed_only_once_typed_in_full(bin_path):
    for partial, full in (("/too", "/tools"), ("/provi", "/providers"), ("/alia", "/alias")):
        a, menu = _menu(run(bin_path, ["sleep:0.8", f"type:{partial}"], per_key_drain=0.05))
        if full in menu:
            a._fail(f"`{partial}` lists the hidden {full}:\n{menu}")
        a, menu = _menu(run(bin_path, ["sleep:0.8", f"type:{full}"], per_key_drain=0.05))
        if full not in menu:
            a._fail(f"`{full}` typed in full is not listed:\n{menu}")


def test_a_hidden_command_is_never_the_suggestion(bin_path):
    raw = run(bin_path, submit("/toolz", "Unknown command"))
    a = TTYAssert(raw)
    row = a.final.find_row("Unknown command: /toolz")
    if row is None:
        a._fail("the unknown-command report is missing")
    if "Did you mean" in a.final.line_text(row):
        a._fail(f"a hidden command was suggested: {a.final.line_text(row)!r}")


def test_teamwork_is_listed_only_with_its_preview(bin_path):
    for extra_args, listed in (([], False), (["--preview=teamwork"], True), (["--preview=execute_code"], False)):
        raw = run(bin_path, ["sleep:0.8", "type:/team"], per_key_drain=0.05, extra_args=extra_args)
        a, menu = _menu(raw)
        if ("/teamwork" in menu) != listed:
            a._fail(f"with {extra_args or 'no preview'} the menu should {'' if listed else 'not '}list /teamwork:\n{menu}")
