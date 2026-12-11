#!/usr/bin/env python3
# PTY 驱动 cc-zig 验证 TUI 输入框渲染(headless 真 tty)。
# 起一个 pty,让 metacodes 以为连了真终端(isatty=true)→ 触发 RenderRegion 输入框。
# 喂几个字符 + /exit,捕获原始 ANSI 输出,打印可读化(转义可见)供核查跳动。
import os
import pty
import signal
import termios
import sys
import time
import select
import re

BIN = sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/metacodes-debug"
keys = sys.argv[2] if len(sys.argv) > 2 else "hi"
ENV = {
    "METACODES_LOG": "*:warn",
    "METACODES_NO_STARTUP_ANIMATION": "1",  # 只测输入框,跳过启动动画
    "METACODES_NO_TERMINAL_SETUP_OFFER": "1",
}


def drain_terminal(fd):
    def ignore(signum, frame):
        pass
    signal.signal(signal.SIGALRM, ignore)
    signal.pthread_sigmask(signal.SIG_UNBLOCK, [signal.SIGALRM])
    signal.setitimer(signal.ITIMER_REAL, 0.5)
    try:
        termios.tcdrain(fd)
    except (termios.error, OSError):
        pass
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)


def start(program, argv, env):
    pid, fd = pty.fork()
    if pid == 0:
        try:
            os.environ.update(env)
            os.execv(program, argv)
        except BaseException as e:
            try:
                os.write(1, f"cannot start {program}: {e}\n".encode("utf-8", "replace"))
                drain_terminal(1)
            finally:
                os._exit(127)
    return pid, fd


def send(fd, data):
    try:
        os.write(fd, data)
    except OSError:
        return False
    return True


def read_for(fd, seconds):
    out = bytearray()
    end = time.time() + seconds
    while time.time() < end:
        if select.select([fd], [], [], 0.05)[0]:
            try:
                data = os.read(fd, 4096)
            except OSError:
                data = b""
            if not data:
                time.sleep(0.05)
            out.extend(data)
    return bytes(out)


def read_to_close(fd, pid, limit):
    out = bytearray()
    status = None
    closed = False
    empty = 0
    end = time.time() + limit
    while time.time() < end:
        if status is None:
            done, st = os.waitpid(pid, os.WNOHANG)
            if done:
                status = st
        if select.select([fd], [], [], 0.05)[0]:
            try:
                data = os.read(fd, 4096)
            except OSError:
                data = b""
            if data:
                out.extend(data)
                empty = 0
                continue
            closed = True
        if closed:
            empty += 1
        if closed and status is not None and empty >= 3:
            break
        if closed:
            time.sleep(0.05)
    return bytes(out), status, closed


def finish(pid, fd, limit=5):
    rest, status, closed = read_to_close(fd, pid, limit)
    if status is None:
        os.kill(pid, signal.SIGKILL)
        status = os.waitpid(pid, 0)[1]
    try:
        os.close(fd)
    except OSError:
        pass
    return rest, status, closed


def run_capture(program, typed, gap):
    # 子进程:exec 二进制(继承 pty 作为 stdin/stdout/stderr → isatty 真)
    pid, fd = start(program, [program, "--permission", "bypassPermissions"], ENV)
    # 父进程:喂输入 + 收输出
    out = bytearray()
    try:
        out.extend(read_for(fd, 0.8))  # 启动 banner + 初始输入框
        # 逐字符喂(模拟打字)——跳动 bug 发生在打字阶段
        # 不提交真实查询(省 model 调用);清空当前行 + /exit 退出
        steps = [(ch.encode(), gap) for ch in typed] + [(b"\x15", 0.3), (b"/exit\r", 0.8)]
        for data, wait in steps:
            if not send(fd, data):
                break
            out.extend(read_for(fd, wait))
    finally:
        rest, status, closed = finish(pid, fd)
        out.extend(rest)
    return bytes(out), status, closed


def exec_failed(status):
    return os.WIFEXITED(status) and os.WEXITSTATUS(status) == 127


def test_missing_binary_reports_the_error_and_exits_127():
    missing = "/nonexistent/metacodes-missing-binary"
    fds_before = sorted(os.listdir("/dev/fd"))
    raw, status, closed = run_capture(missing, "hi", 0.25)
    text = raw.decode("utf-8", "replace")
    assert f"cannot start {missing}: " in text, text
    assert "No such file or directory" in text, text
    assert exec_failed(status), status
    assert closed, "the terminal stayed open: a process from the failed start kept running"
    assert sorted(os.listdir("/dev/fd")) == fds_before, "the pty descriptor was not closed"
    try:
        os.waitpid(-1, os.WNOHANG)
    except ChildProcessError:
        pass
    else:
        raise AssertionError("a child of the failed start was left unreaped")


def main():
    try:
        raw, status, _ = run_capture(BIN, keys, 0.25)
    except Exception as e:  # noqa: BLE001
        print(f"[ERROR] PTY 运行失败: {e}", file=sys.stderr)
        sys.exit(2)
    # 可读化:把 ESC 转成 <ESC>,统计关键 ANSI
    shown = raw.replace(b"\x1b", b"<ESC>").decode("utf-8", "replace")
    if exec_failed(status):
        print(f"[ERROR] 子进程启动失败(退出码 127),已读到的输出:\n{shown}", file=sys.stderr)
        sys.exit(2)
    sys.stdout.write("=== 可读化输出(<ESC> = 0x1b)===\n")
    sys.stdout.write(shown)
    sys.stdout.write("\n=== 统计 ===\n")
    ups = re.findall(rb"\x1b\[(\d*)A", raw)              # cursor up N
    print("cursor-up 序列(每次按键回顶应是小数字,如 1/2,不应递增):", [u.decode() or "1" for u in ups])
    print("box 上边框 ╭ 次数:", raw.count("╭".encode()))
    print("box 下边框 ╰ 次数:", raw.count("╰".encode()))
    print("❯ pointer 次数:", raw.count("❯".encode()))
    print("footer '? for shortcuts' 次数:", raw.count(b"? for shortcuts"))
    print("含 \\x1b[2J(全屏清,应为 0):", raw.count(b"\x1b[2J"))


if sys.argv[1:2] == ["--self-test"]:
    test_missing_binary_reports_the_error_and_exits_127()
    print("=== PTY 子进程启动失败测试 PASS ===")
    sys.exit(0)
main()
