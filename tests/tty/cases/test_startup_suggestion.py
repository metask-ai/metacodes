"""The startup suggestion (`suggestion: explain or improve <file>`, from `git log -1
--name-only`) is printed before the first prompt, so the prompt waits for git. A slow
git must not hold it back: on a macOS runner `/usr/bin/git` is Xcode's shim, whose
first calls with a cold xcrun cache run `xcodebuild -license check` and `-find git`
(1.3-2.3 s), and the prompt used to wait up to 2 s for it. Past a short wait there is
no suggestion, but git is left to finish (a shim killed early never warms its cache,
and every later start would find it cold again) and stopped when the REPL ends. A git
that answers in time still gives a suggestion.

git runs with an empty environment (default search path), so a stand-in on PATH is
never reached. The slow git is a real one that blocks: the working directory's
`.git/HEAD` is a FIFO, and git waits in open() until the case opens the other end. The
git that answers is a repository with one commit. POSIX only: no FIFOs on Windows.
"""
import os
import shutil
import subprocess
import sys
import threading
import time

from screen import Screen, str_width
from tty_driver import READY, case_tmpdir, run

try:
    from e2e_helpers import SkipTest
except Exception:  # noqa: BLE001
    class SkipTest(Exception):
        pass

PLACEHOLDER = 'Try "fix typecheck errors"'.encode()
LEAD = "  suggestion: explain or improve "
WIDE_NAME = "这是一个放不进八十列终端一行里的很长很长的中文文件名称.md"


def _need_git():
    if sys.platform == "win32":
        raise SkipTest("the blocking repository needs a FIFO")
    if shutil.which("git") is None:
        raise SkipTest("git is not installed")


def _blocking_repo():
    """A directory git takes for a repository and then blocks in: HEAD is a FIFO."""
    repo = case_tmpdir("cc-tty-git-blocks-")
    os.makedirs(os.path.join(repo, ".git", "objects"))
    os.makedirs(os.path.join(repo, ".git", "refs"))
    os.mkfifo(os.path.join(repo, ".git", "HEAD"))
    return repo


def _git_waits_at(repo):
    """Whether a git is blocked opening the FIFO HEAD. Opening the writing end
    succeeds only then, and releases it: git reads an empty HEAD and gives up."""
    try:
        fd = os.open(os.path.join(repo, ".git", "HEAD"), os.O_WRONLY | os.O_NONBLOCK)
    except OSError:  # ENXIO: nobody has it open for reading
        return False
    os.close(fd)
    return True


def _one_commit_repo(path="src/recent_change.zig"):
    """A repository whose last commit touched `path`, and whose git has answered the
    REPL's own call once: a cold Xcode shim (macOS) answers in time only once it has
    run to the end."""
    repo = case_tmpdir("cc-tty-git-answers-")
    file = os.path.join(repo, *path.split("/"))
    os.makedirs(os.path.dirname(file), exist_ok=True)
    with open(file, "w", encoding="utf-8") as f:
        f.write("// one\n")
    git = ["git", "-C", repo, "-c", "user.name=tty", "-c", "user.email=tty@example.invalid"]
    for args in (["init", "-q"], ["add", "."], ["commit", "-q", "-m", "one"]):
        subprocess.run(git + args, check=True, capture_output=True)
    subprocess.run(["/usr/bin/env", "git", "-c", "core.quotePath=false", "log", "-1",
                    "--name-only", "--pretty=format:"], cwd=repo, env={}, capture_output=True)
    return repo


def _suggestion_rows(bin_path, path, cols=80):
    raw = run(bin_path, [READY], cwd=_one_commit_repo(path), term_size=(24, cols))
    screen = Screen(24, cols, autowrap=True)
    screen.feed(raw)
    rows = [screen.line_text(r).rstrip() for r in range(24)]
    at = next((r for r, text in enumerate(rows) if text.startswith(LEAD)), None)
    assert at is not None, "the suggestion is missing"
    return raw, rows[at], rows[at + 1]


def _start(bin_path, cwd, events=()):
    """The output, and how long after the start the empty prompt came (its
    placeholder, what READY waits for; ESC[?2004h is not sent for a missing or
    dumb TERM)."""
    timeline = []
    started = time.monotonic()
    raw = run(bin_path, [READY, *events], timeline=timeline, cwd=cwd)
    prompt = raw.find(PLACEHOLDER)
    assert prompt >= 0, "the empty prompt never came"
    end = prompt + len(PLACEHOLDER)
    return raw, next(t for t, size in timeline if size >= end) - started


def test_a_slow_git_does_not_hold_back_the_first_prompt(bin_path):
    _need_git()
    repo = _blocking_repo()
    # 1.8 s in, after the prompt stopped waiting (and after the 1.5 s below): git must
    # still be running, not killed when the prompt gave up on it.
    waiting = []
    timer = threading.Timer(1.8, lambda: waiting.append(_git_waits_at(repo)))
    timer.start()
    try:
        raw, after = _start(bin_path, repo, ["strictsleep:2.0"])
    finally:
        timer.join()
    assert after < 1.5, f"the first prompt came {after:.2f} s after the start: it waited for git"
    assert b"suggestion:" not in raw, "a git that did not answer gave a suggestion"
    assert waiting == [True], "git was stopped when the prompt gave up on it; a cold Xcode shim would never warm"


def test_a_git_still_waiting_is_stopped_when_the_repl_ends(bin_path):
    _need_git()
    repo = _blocking_repo()
    _start(bin_path, repo)
    assert not _git_waits_at(repo), "the REPL ended and left its git running"


def test_a_git_that_answers_in_time_still_gives_the_suggestion(bin_path):
    _need_git()
    raw, _ = _start(bin_path, _one_commit_repo())
    assert b"suggestion: explain or improve src/recent_change.zig" in raw, \
        "the suggestion from git's answer is missing"


def test_a_path_that_fits_the_row_is_printed_whole(bin_path):
    _need_git()
    raw, row, below = _suggestion_rows(bin_path, "src/recent_change.zig")
    assert b"\x1b[2m  suggestion: explain or improve src/recent_change.zig\x1b[0m\r\n\r\n" in raw, \
        "a path that fits is no longer printed as it was"
    assert (row, below) == (LEAD + "src/recent_change.zig", ""), (row, below)


def test_a_path_wider_than_the_row_gives_the_file_name_alone(bin_path):
    _need_git()
    path = "apps/cli/src/app/terminal_setup/apple_terminal.zig"
    assert len(LEAD + path) > 80
    _, row, below = _suggestion_rows(bin_path, path)
    assert below == "", f"the suggestion wrapped onto a second row: {row!r} / {below!r}"
    assert row == LEAD + "apple_terminal.zig", row


def test_a_file_name_wider_than_the_row_is_cut_with_an_ellipsis(bin_path):
    _need_git()
    name = "a_file_name_far_too_long_for_one_row_of_an_eighty_column_terminal.zig"
    assert len(LEAD + name) > 80
    _, row, below = _suggestion_rows(bin_path, "notes/" + name)
    assert below == "", f"the suggestion wrapped onto a second row: {row!r} / {below!r}"
    assert row == LEAD + name[:45] + "…", row
    assert len(row) == 79, len(row)


def test_a_chinese_path_that_fits_the_row_is_printed_as_its_text(bin_path):
    _need_git()
    _, row, below = _suggestion_rows(bin_path, "文档/说明.md")
    assert (row, below) == (LEAD + "文档/说明.md", ""), (row, below)


def test_a_long_chinese_file_name_is_cut_by_columns_on_one_row(bin_path):
    _need_git()
    assert str_width(LEAD + "笔记/" + WIDE_NAME) > 80
    _, row, below = _suggestion_rows(bin_path, "笔记/" + WIDE_NAME)
    assert below == "", f"the suggestion wrapped onto a second row: {row!r} / {below!r}"
    assert "\\" not in row, f"the row shows git's escapes: {row!r}"
    assert row == LEAD + WIDE_NAME[:22] + "…", row
    assert str_width(row) == 78, str_width(row)


def test_a_path_git_still_quotes_gives_its_file_name_and_whole_escapes(bin_path):
    _need_git()
    _, row, below = _suggestion_rows(bin_path, "notes/x" + "\t" * 30 + ".zig")
    assert below == "", f"the suggestion wrapped onto a second row: {row!r} / {below!r}"
    assert row == LEAD + '"x' + "\\t" * 21 + "…", row
