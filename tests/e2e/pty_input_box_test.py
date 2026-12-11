#!/usr/bin/env python3
"""PTY 输入框渲染回归测试(自断言,无需真实模型 / token)。

用 pty.fork 起 metacodes 让它以为连了真终端(isatty=true)→ 触发 RenderRegion
输入框渲染。逐字符喂键(只在打字阶段验证,**不提交查询**,故不打模型、可进默认 CI),
捕获原始 ANSI 字节,断言:

  1. 每帧回顶的 cursor-up(`ESC[<n>A`)序列稳定(只含小数字、不递增)
     —— 这是"输入框跳动" bug 的精确回归点(修复前会递增/出现大数字)。
  2. 框元素每帧齐全且数量一致(上边框 ╭ / 下边框 ╰ / ❯ / footer)。
  3. 从不出现 `ESC[2J`(全屏清屏)—— 不碰 scrollback 的硬规则。
  4. 退出干净(show cursor `ESC[?25h`)。

退出码:0 = 全部通过;1 = 有断言失败(打印失败详情);2 = 运行/环境错误。

用法:pty_input_box_test.py [BIN]
      pty_input_box_test.py --self-test   (子进程启动失败的自检,不需要二进制)
"""
import os
import pty
import signal
import termios
import sys
import time
import select
import re

BIN = sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/metacodes-debug"
KEYS = "abc"  # 打字 3 个普通字符触发 3 次重画(跳动会在这阶段暴露)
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


def run_capture(program, keys, gap):
    pid, fd = start(program, [program, "--permission", "bypassPermissions"], ENV)
    out = bytearray()
    try:
        out.extend(read_for(fd, 0.8))  # banner + 初始输入框
        # 逐字符打字(跳动 bug 在此阶段暴露)
        # Ctrl+U 清行(不提交,省 model 调用);/exit 退出
        steps = [(ch.encode(), gap) for ch in keys] + [(b"\x15", 0.3), (b"/exit\r", 0.8)]
        for data, wait in steps:
            if not send(fd, data):
                break
            out.extend(read_for(fd, wait))
    finally:
        rest, status, closed = finish(pid, fd)
        out.extend(rest)
    return bytes(out), status, closed


def visible(raw):
    return raw.replace(b"\x1b", b"<ESC>").decode("utf-8", "replace")


def exec_failed(status):
    return os.WIFEXITED(status) and os.WEXITSTATUS(status) == 127


def test_missing_binary_reports_the_error_and_exits_127():
    missing = "/nonexistent/metacodes-missing-binary"
    fds_before = sorted(os.listdir("/dev/fd"))
    raw, status, closed = run_capture(missing, KEYS, 0.3)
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
    if not os.access(BIN, os.X_OK):
        print(f"[SKIP] 二进制不存在/不可执行: {BIN}", file=sys.stderr)
        return 2
    try:
        raw, status, _ = run_capture(BIN, KEYS, 0.3)
    except Exception as e:  # noqa: BLE001
        print(f"[ERROR] PTY 运行失败: {e}", file=sys.stderr)
        return 2
    shown = visible(raw)
    if exec_failed(status):
        print(f"[ERROR] 子进程启动失败(退出码 127),已读到的输出:\n{shown}", file=sys.stderr)
        return 2

    failures = []

    # 必须真的渲染了输入框(否则可能根本没进 RenderRegion 路径 → 测试无意义)
    n_top = raw.count("╭".encode())
    n_bot = raw.count("╰".encode())
    n_ptr = raw.count("❯".encode())
    n_foot = raw.count(b"? for shortcuts")
    if n_top == 0 or n_ptr == 0:
        print(f"[ERROR] 未检测到输入框渲染(╭={n_top} ❯={n_ptr})——pty 可能没驱动到 tty 路径,已读到的输出:\n{shown}",
              file=sys.stderr)
        return 2

    # 断言 1:每帧框元素齐全(上=下边框数,且 ❯/footer 与边框同数)
    if not (n_top == n_bot == n_ptr == n_foot):
        failures.append(f"框元素数量不一致:╭={n_top} ╰={n_bot} ❯={n_ptr} footer={n_foot}(应全相等)")

    # 断言 2(核心:防跳动):cursor-up `ESC[<n>A` 的 n 必须都是小数字(<=区高,这里<=3),
    #   且整段序列不出现"递增漂移"。修复前回顶用总行数(4)或随帧递增。
    ups = [int(m.decode() or "1") for m in re.findall(rb"\x1b\[(\d*)A", raw)]
    big = [n for n in ups if n > 3]
    if big:
        failures.append(f"cursor-up 出现大跨度回退 {big}(应 <=3;说明框在漂移/跳动)")
    # 检测单调递增漂移:连续 3 个严格递增即判失败
    for i in range(len(ups) - 2):
        if ups[i] < ups[i + 1] < ups[i + 2]:
            failures.append(f"cursor-up 连续递增 {ups[i:i+3]}(典型逐帧上漂)")
            break

    # 断言 3:绝不全屏清屏(碰 scrollback)
    n_2j = raw.count(b"\x1b[2J")
    if n_2j != 0:
        failures.append(f"出现 {n_2j} 次 ESC[2J(全屏清屏,会清掉 scrollback;输入框重绘不应用它)")

    # 断言 4:退出 show cursor
    if raw.count(b"\x1b[?25h") == 0:
        failures.append("未检测到 show-cursor(ESC[?25h);退出可能留隐藏光标")

    if failures:
        print("=== PTY 输入框测试 FAIL ===")
        for f in failures:
            print("  ✗ " + f)
        print(f"  (cursor-up 序列={ups})")
        print(f"  已读到的输出:\n{shown}")
        return 1

    print("=== PTY 输入框测试 PASS ===")
    print(f"  框={n_top} 帧,cursor-up 序列={ups}(稳定不漂),ESC[2J=0,show-cursor ✓")
    return 0


if __name__ == "__main__":
    if sys.argv[1:2] == ["--self-test"]:
        test_missing_binary_reports_the_error_and_exits_127()
        print("=== PTY 子进程启动失败测试 PASS ===")
        sys.exit(0)
    sys.exit(main())
