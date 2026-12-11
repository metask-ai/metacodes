#!/usr/bin/env python3
# PTY 驱动 cc-zig 验证 TUI 输入框渲染(headless 真 tty)。
# 起一个 pty,让 metacodes 以为连了真终端(isatty=true)→ 触发 RenderRegion 输入框。
# 喂几个字符 + /exit,捕获原始 ANSI 输出,打印可读化(转义可见)供核查跳动。
import os
import pty
import signal
import sys
import time
import select
import re

BIN = sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/metacodes-debug"
keys = sys.argv[2] if len(sys.argv) > 2 else "hi"


def start(program, argv, env):
    pid, fd = pty.fork()
    if pid == 0:
        try:
            os.environ.update(env)
            os.execv(program, argv)
        except BaseException as e:
            try:
                os.write(1, f"cannot start {program}: {e}\n".encode())
            finally:
                os._exit(127)
    return pid, fd


def read_until_closed(fd, limit):
    out = bytearray()
    end = time.time() + limit
    while time.time() < end:
        if select.select([fd], [], [], 0.1)[0]:
            try:
                data = os.read(fd, 4096)
            except OSError:
                return bytes(out), True
            if not data:
                return bytes(out), True
            out.extend(data)
    return bytes(out), False


def test_missing_binary_reports_the_error_and_exits_127():
    missing = "/nonexistent/metacodes-missing-binary"
    pid, fd = start(missing, [missing], {})
    raw, closed = read_until_closed(fd, 10)
    if not closed:
        os.kill(pid, signal.SIGKILL)
    _, status = os.waitpid(pid, 0)
    os.close(fd)
    text = raw.decode("utf-8", "replace")
    assert f"cannot start {missing}: " in text, text
    assert closed, "the terminal stayed open: a process from the failed start kept running"
    assert os.WIFEXITED(status) and os.WEXITSTATUS(status) == 127, status


def main():
    # 子进程:exec 二进制(继承 pty 作为 stdin/stdout/stderr → isatty 真)
    pid, fd = start(BIN, [BIN, "--permission", "bypassPermissions"], {
        "METACODES_LOG": "*:warn",
        "METACODES_NO_STARTUP_ANIMATION": "1",  # 只测输入框,跳过启动动画
        "METACODES_NO_TERMINAL_SETUP_OFFER": "1",
    })

    # 父进程:喂输入 + 收输出
    out = bytearray()
    def drain(timeout=0.4):
        end = time.time() + timeout
        while time.time() < end:
            r, _, _ = select.select([fd], [], [], 0.1)
            if r:
                try:
                    data = os.read(fd, 4096)
                except OSError:
                    return
                if not data:
                    return
                out.extend(data)
    drain(0.8)                      # 启动 banner + 初始输入框
    for ch in keys:                 # 逐字符喂(模拟打字)——跳动 bug 发生在打字阶段
        os.write(fd, ch.encode())
        drain(0.25)
    # 不提交真实查询(省 model 调用);清空当前行 + /exit 退出
    os.write(fd, b"\x15")           # Ctrl+U 清行
    drain(0.3)
    os.write(fd, b"/exit\r")        # 退出
    drain(0.8)
    try:
        os.close(fd)
    except OSError:
        pass
    try:
        os.waitpid(pid, 0)
    except OSError:
        pass

    raw = bytes(out)
    # 可读化:把 ESC 转成 <ESC>,统计关键 ANSI
    vis = raw.replace(b"\x1b", b"<ESC>")
    sys.stdout.write("=== 可读化输出(<ESC> = 0x1b)===\n")
    sys.stdout.write(vis.decode("utf-8", "replace"))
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
