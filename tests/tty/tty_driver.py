"""PTY 驱动器 —— 起二进制(isatty=true)、设窗口大小、按高层键序列喂键、抓字节。

复用 tests/e2e/pty_probe.py 的 fork/drain 心法,参数化成可复用 run()。

双后端:
  - POSIX:pty.fork + TIOCSWINSZ(原实现,零变化)。
  - Windows:ConPTY(pywinpty)。子进程拿到真 pseudo console(isatty=true),键序列
    以 VT 字节写入、由 ConPTY 翻译成 console input;输出是 ConPTY **重合成**的标准 VT
    序列(CUP/EL/SGR…),screen.py 按 VT 语义回放,断言语义等价。依赖:pip install pywinpty。

等待语义(事件 + sleep 上限结合,2026-07-18):
  - `sleep:N` = **settle 睡眠**:至多 N 秒,连续 QUIET_SLEEP 秒无新输出字节即提前返回。
    可靠性依据:生成/工具执行期 watcher 以 100ms poll 超时驱动 spinner 重画
    (tui_backend.zig watcherMain),TUI 忙时流不会静默 >0.1s;静默 0.8s ⇔ turn 结束或
    等待输入。N 仍是最坏情况兜底(行为等价旧全睡语义的上界)。
  - `strictsleep:N` = 旧语义,睡满 N 秒。**时序断言**(逐帧快照/否定断言"N 秒内不出现
    X")必须用它——settle 提前退出会把这类窗口静默削短。
  - `wait:PATTERN:N` = 等渲染后的屏幕任一行含 PATTERN(至多 N 秒),命中后短 settle
    防抓半帧。超时不抛错(交给用例自身断言给出屏幕 diff)。
  - `waitbytes:ESCAPED:N` = 等原始字节流出现某序列(\\xNN 转义,至多 N 秒),命中即返回、
    不 settle;等不到抛 AssertionError。给"动画进行中"这类没有稳定屏幕文本可等的时刻用。
  两后端共享同一份实现(_Capture),只有"读一片字节"原语按平台实现——语义永不分叉。
  POSIX 上程序还会在输入循环要阻塞时发输入标记(README「输入事件」):按键、启动、命中后、
  收尾的等待在标记到达时立即结束,上面的静默阈值只在标记不来时兜底。

空闲期(不在生成)按 Enter 提交命令之后,**不要用 sleep: 等结果**,用 wait_for()/submit():
  - 空闲期没有 spinner,流的静默不代表画面已到。hosted Windows runner 上 ConPTY 回显慢,
    `sleep:0.4` + 收尾 0.6s 静默就截屏,截到的是还没提交的输入框(TTY (Windows) job
    117303780270,test_task_tab T29)。
  - 在两次读输入之间发的键,POSIX 上会被丢掉:readLineRaw 返回时复原终端、下一次读输入
    进 raw mode,生成期开始进 raw mode、结束时复原,这几处都是 TCSAFLUSH,丢掉这之间收到
    的输入(用 SIGSTOP 卡住 REPL 复现过:旧的 `sleep:0.2` 后接着打的 `/goal budget 42` 整条
    丢失)。所以提交后先等 READY(新的空输入框)再打字;要在生成期按键,先
    wait_for("esc to interrupt") 等进入生成态;生成结束后再发键,等 IDLE。
    进程第一次进 raw mode 例外:启动期间(探测、启动动画、App.init)敲的键都留给第一个
    输入框(input.enterRawMode),而且整体作为一次粘贴进去——换行是文本、不提交;要在启动后
    提交命令,先等 READY 再打字。
  - 生成期的 sleep: 本身会等(spinner 每 100ms 重画,turn 结束才静默),但只等到静默,
    不保证下一个输入框已经画出来。
"""
import atexit
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

IS_WINDOWS = sys.platform == "win32"
if not IS_WINDOWS:
    import pty
    import select
    import struct
    import fcntl
    import termios

# settle 静默阈值:必须显著大于 TUI 忙时最大重画间隔(spinner poll 100ms)与
# slow_mock_server 的 __DELAY__ 分片(≤0.5s;注意 delay 期间 spinner 仍在重画,
# 真正的静默只出现在 turn 结束/等输入时)。
QUIET_SLEEP = 0.8
# 键间 drain 的静默阈值:回显重画在写键后 ~毫秒级到达,0.2s 足够;打字落在生成期时
# 流本就不静默,退化为睡满 per_key_drain(与旧行为一致)。
QUIET_KEY = 0.2
# wait: 命中后的短 settle,防止断言抓到重画中途的半帧。
SETTLE_AFTER_HIT = 0.3
# 收尾(两后端同一份,_Capture.finish):最后一个事件之后,收到输出静默 TAIL_QUIET 秒为止,
# 至多 TAIL_MAX 秒。只为收齐"已在路上"的字节(POSIX pty 几乎即时,ConPTY 重合成有延迟);
# 断言哪一刻的画面由用例的事件写明(wait:/sleep:/strictsleep:)。#220 之前 POSIX 固定收
# 0.5s、ConPTY 等静默,同一用例在两个平台上断言的是不同时刻的画面。
TAIL_QUIET = 0.6
TAIL_MAX = 6.0
# 关掉终端后等子进程退出的上限。以前是无超时 waitpid:一个不退出的子进程会把整个 runner
# 挂死,在 CI 上吃满 job 超时(#222)。超时即 SIGKILL 并让该用例失败——不退出本身就是 bug。
EXIT_GRACE = 15.0
INPUT_MARKS = not IS_WINDOWS
KEY_GAP = 0.03
# 用例里等屏幕条件的上限。成功路径命中即返回,上限给足不增加耗时;只有失败路径等满,
# 然后由用例的断言给出屏幕 diff。
WAIT_S = 20
FIRST_FRAME_S = 10.0


def wait_for(pattern, timeout=WAIT_S):
    """等屏幕任一行含 pattern 的事件(wait: 语义:超时不抛错)。"""
    return f"wait:{pattern}:{timeout}"


def idle_footer(footer, timeout=WAIT_S):
    return f"waitline:{footer}:{timeout}"


# 空输入框已画出(灰色 placeholder,render_region.zig)⇒ 这一次 readLineRaw 已进 raw mode,
# 此后打的字不会被 TCSAFLUSH 丢。不会被旧画面误命中:打字时框里是刚打的字,提交时
# readLineRaw 擦掉旧框,新框画出来它才再出现。注意生成期的输入框也显示它:模型 turn 结束后
# 要发键,等 IDLE。
READY = wait_for('Try "fix typecheck errors"')
# 空闲输入框已画出:footer 整行等于空闲态文案——生成期同一行会多出 ` · esc to interrupt`。
# 只对 bypassPermissions、没有 agent 的会话成立(footer 文案随 mode 和 agent 入口变)。
IDLE = idle_footer("⏵⏵ bypass permissions on (shift+tab to cycle)")


def submit(command, rendered, timeout=WAIT_S):
    """等空输入框,提交一条命令,再等它的产物 rendered 上屏(见模块文档)。

    可以串起来:每条开头的 READY 会等上一条处理完。所以中间各条的 rendered 屏上早有了也
    无妨,决定截屏时刻的只有最后一条——它必须是屏上还没有的文本,而且在输出收尾时仍在屏上
    (比一屏长的输出会把开头滚出去,那样会等满超时)。输入行 `❯ <command>` 里的子串会在
    提交前就命中,直接拒绝。
    """
    if rendered in "❯ " + command:
        raise ValueError(f"rendered={rendered!r} 出现在输入行里,提交前就会命中")
    return [READY, f"type:{command}", "key:enter", wait_for(rendered, timeout)]


# 高层键名 → 字节
SPECIAL = {
    "enter": b"\r",
    "shift_enter": b"\x1b[13;2u",  # CSI u
    "ctrl_enter": b"\x1b[13;5u",
    "ctrl_j": b"\n",
    "backspace": b"\x7f",
    "ctrl_h": b"\x08",
    "left": b"\x1b[D",
    "right": b"\x1b[C",
    "up": b"\x1b[A",
    "down": b"\x1b[B",
    "home": b"\x1b[H",
    "end": b"\x1b[F",
    "shift_tab": b"\x1b[Z",
    "shift_tab_csi_u": b"\x1b[9;2u",
    "shift_tab_modify_other_keys": b"\x1b[27;2;9~",
    "tab": b"\t",
    "ctrl_u": b"\x15",
    "ctrl_y": b"\x19",
    "ctrl_w": b"\x17",
    "ctrl_k": b"\x0b",
    "ctrl_c": b"\x03",
    "ctrl_d": b"\x04",
    "ctrl_o": b"\x0f",
    "ctrl_x": b"\x18",
    "ctrl_t": b"\x14",
    "ctrl_l": b"\x0c",
    "ctrl_r": b"\x12",
    "esc": b"\x1b",
}

KEEPALIVE = b"0011Ignore"


class _KeepaliveFilter:
    """流式滤除 pywinpty agent 的 keepalive 标记(可能跨 recv 块被切开)。

    旧实现按整包比对(data == KEEPALIVE),流合并场景漏滤(review-2 P2 记档):
    标记混进输出既污染断言,也会打破 settle 静默检测(早退永不触发)。本类跨块匹配:
    尾部凡是标记真前缀的字节先扣住(carry ≤ len-1 字节),拼上下一块再判;
    run 结束 flush() 把扣住的合法尾字节还回输出。
    """

    def __init__(self):
        self._carry = b""

    def feed(self, data):
        buf = self._carry + data
        self._carry = b""
        buf = buf.replace(KEEPALIVE, b"")
        for k in range(min(len(KEEPALIVE) - 1, len(buf)), 0, -1):
            if buf.endswith(KEEPALIVE[:k]):
                self._carry = buf[-k:]
                buf = buf[:-k]
                break
        return buf

    def flush(self):
        c, self._carry = self._carry, b""
        return c


class _InputMarks:
    PATTERN = re.compile(rb"\x1b\]7717;input-taken;(\d+);(\d+);(\d+)\x07")
    HEAD = b"\x1b]7717;input-taken;"

    def __init__(self):
        self._carry = b""
        self.seen = []

    def feed(self, data, offset):
        buf = self._carry + data
        self._carry = b""
        kept = bytearray()
        start = 0
        for m in self.PATTERN.finditer(buf):
            kept += buf[start:m.start()]
            self.seen.append((offset + len(kept), int(m.group(1)), (int(m.group(2)), int(m.group(3)))))
            start = m.end()
        rest = buf[start:]
        cut = self._partial_tail(rest)
        self._carry = rest[cut:]
        kept += rest[:cut]
        return bytes(kept)

    def _partial_tail(self, buf):
        at = buf.rfind(b"\x1b", max(0, len(buf) - len(self.HEAD) - 20))
        if at < 0:
            return len(buf)
        tail = buf[at:]
        if self.HEAD.startswith(tail) or (tail.startswith(self.HEAD) and tail[len(self.HEAD):].replace(b";", b"").isdigit()):
            return at
        return len(buf)

    def flush(self):
        c, self._carry = self._carry, b""
        return c

    def caught_up(self, written, size, at_or_after=0):
        if not self.seen:
            return False
        pos, taken, drawn_for = self.seen[-1]
        return pos >= at_or_after and taken >= written and drawn_for == size


class _Capture:
    """输出捕获 + 全部等待原语(两后端共享同一份实现)。

    read_once(slice_s) 由后端注入:阻塞至多 slice_s 秒;返回本次新字节
    (b"" = 本片无输出;None = EOF/不可恢复错误)。平台差异(select 对象、
    keepalive 过滤、宽字符)全部在 read_once 内消化,等待语义这里只有一份。
    """

    def __init__(self, read_once, rows, cols, timeline=None, resizes=None):
        self._read_once = read_once
        # 可选:每收到一片字节记 (time.monotonic(), 累计字节数),供时序断言(见 arrival_time)。
        self.timeline = timeline
        # 可选:[(字节偏移, rows, cols)],首项是起始尺寸;每个 resize:/resize-now: 事件追加一项,偏移 =
        # 改尺寸那一刻已收到的字节数。驱动就是终端:改尺寸时它显示的正是这些字节,之后到的
        # 字节按新尺寸画——TTYAssert(resizes=) 在同一偏移重排回放(见 Screen.resize)。
        self.resizes = resizes
        if resizes is not None:
            resizes.append((0, rows, cols))
        self.out = bytearray()
        self.rows = rows
        self.cols = cols
        self.eof = False
        self._screen = None
        self._fed = 0
        self.marks = _InputMarks()
        self.size = (rows, cols)
        self.written = 0
        self.last_write = 0.0

    def note_written(self, n):
        self.written += n
        self.last_write = time.monotonic()

    def input_taken(self, at_or_after=0):
        return INPUT_MARKS and self.marks.caught_up(self.written, self.size, at_or_after)

    def key_settled(self):
        return self.input_taken() and time.monotonic() - self.last_write >= KEY_GAP

    def _pump(self, slice_s):
        """读一片。返回 True 当且仅当收到了新字节。"""
        if self.eof:
            return False
        data = self._read_once(slice_s)
        if data is None:
            self.eof = True
            self.out.extend(self.marks.flush())
            return False
        data = self.marks.feed(data, len(self.out))
        if data:
            self.out.extend(data)
            if self.timeline is not None:
                self.timeline.append((time.monotonic(), len(self.out)))
            return True
        return False

    def drain(self, timeout, until=None):
        """严格 drain:持续收字节直到窗口睡满(strictsleep/resize);给了 until 则它成立即返回。"""
        until = until if INPUT_MARKS else None
        end = time.time() + timeout
        while time.time() < end and not self.eof:
            if until is not None and until():
                return
            self._pump(0.05 if until is None else 0.01)

    def drain_settle(self, timeout, quiet, until=None):
        """settle drain:至多 timeout 秒;连续 quiet 秒无新字节、或给了 until 且它成立即提前返回。"""
        until = until if INPUT_MARKS else None
        start = time.time()
        end = start + timeout
        last = start
        while True:
            now = time.time()
            if now >= end or self.eof or (now - last) >= quiet:
                return
            if until is not None and until():
                return
            if self._pump(0.05 if until is None else 0.01):
                last = time.time()

    def settle_after_hit(self):
        hit = len(self.out)
        self.drain(SETTLE_AFTER_HIT, until=lambda: self.input_taken(hit))

    def finish(self):
        """收尾:两后端共用,见 TAIL_QUIET/TAIL_MAX。"""
        end = len(self.out)
        self.drain_settle(TAIL_MAX, TAIL_QUIET, until=lambda: self.input_taken(end))

    def screen_has(self, pattern):
        """渲染后的屏幕任一行含 pattern(增量喂持久 Screen;feed 自带跨块残留缓冲)。"""
        if self._screen is None:
            from screen import Screen
            self._screen = Screen(self.rows, self.cols)
        if self._fed < len(self.out):
            self._screen.feed(bytes(self.out[self._fed:]))
            self._fed = len(self.out)
        sc = self._screen
        return any(pattern in sc.line_text(r) for r in range(sc.rows))

    def screen_has_line(self, text):
        """渲染后的屏幕某一行(去首尾空白)恰好等于 text。区别于 screen_has 的子串匹配:
        刚提交的命令回显(`❯ !echo X`)含 X,只有输出行本身才整行等于 X。"""
        self.screen_has("")  # 把新输出喂进持久 Screen
        sc = self._screen
        return any(sc.line_text(r).strip() == text for r in range(sc.rows))

    def wait_line(self, text, timeout):
        """等屏幕出现整行 text,至多 timeout 秒;命中后短 settle。超时返回 False。"""
        end = time.time() + timeout
        while True:
            if self.screen_has_line(text):
                self.settle_after_hit()
                return True
            if time.time() >= end or self.eof:
                return False
            self._pump(0.1)

    def wait_bytes(self, needle, timeout):
        """等原始输出流出现 needle(字节子串),至多 timeout 秒;命中即返回,不 settle。"""
        end = time.time() + timeout
        while True:
            if needle in self.out:
                return True
            if time.time() >= end or self.eof:
                return False
            self._pump(0.02)

    def wait_pattern(self, pattern, timeout):
        """等屏幕出现 pattern,至多 timeout 秒;命中后短 settle。超时静默返回 False。"""
        end = time.time() + timeout
        while True:
            if self.screen_has(pattern):
                self.settle_after_hit()
                return True
            if time.time() >= end or self.eof:
                return False
            self._pump(0.1)


# 用例自建的临时目录(工作目录、指定的 HOME)。runner 每个用例结束后删(release_case_dirs),
# 失败的用例也删;进程退出再兜一次。run() 自己的 ephemeral HOME 由 run() 删。以前这类目录
# 用完不删,全量跑一次留下约 11 个(#222)。
_CASE_DIRS = []


def case_tmpdir(prefix):
    path = tempfile.mkdtemp(prefix=prefix)
    _CASE_DIRS.append(path)
    return path


def release_case_dirs():
    while _CASE_DIRS:
        shutil.rmtree(_CASE_DIRS.pop(), ignore_errors=True)


atexit.register(release_case_dirs)


def runs_alone(reason):
    """标记一个用例占用本机固定资源(固定端口、固定路径),不能与别的用例同时跑。

    `run_tty_tests.py --jobs N` 把这样的用例从并行分片里拿出来,并行阶段结束后单独逐个跑;
    串行和 `--shard` 照旧按顺序跑。reason 写明占的是什么,也就是不能并行的原因。
    用例的临时目录(case_tmpdir)、HOME(run() 的 ephemeral home)和 mock server 的
    端口(绑 0,系统分配)本来就各用各的,不需要标。"""
    if not reason:
        raise ValueError("runs_alone needs the shared resource as its reason")

    def mark(fn):
        fn.tty_runs_alone = reason
        return fn
    return mark


def _set_winsize(fd, rows, cols):
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))


def _build_env(base_url, env):
    """两后端共用的隔离 env。"""
    full_env = dict(os.environ)
    full_env["METACODES_LOG"] = "*:warn"
    full_env["FORCE_COLOR"] = "1"  # 锁 basic_16,让 accent/warn 是固定标准色 SGR
    # 离线:跳过启动期 probeModels 网络调用——它在无网/沙箱里会 hang,导致 REPL 永不渲染
    # (实测根因:pty 下 0 字节 = 卡在 probeModels,非 drain 时序)。
    full_env["METACODES_NO_PROBE"] = "1"
    # 启动动画(tui/splash.zig)会在 banner 前占 ~1.5s 并原地重绘数十帧;布局类用例断言的是
    # 它之后的画面。默认关,test_startup_splash 经 env 参数传 None 打开。
    full_env["METACODES_NO_STARTUP_ANIMATION"] = "1"
    full_env["METACODES_NO_TERMINAL_SETUP_OFFER"] = "1"
    if INPUT_MARKS:
        full_env["METACODES_TTY_INPUT_MARKS"] = "1"
    # Offline UI tests use a dead base_url and never send a real model request.
    # OAuth removed the old built-in token fallback, so provide a dummy bearer
    # only for that offline path. Live model tests pass base_url=None and must
    # keep the user's real env/OAuth credential resolution intact.
    if base_url:
        full_env.setdefault("METASK_API_KEY", "tty-dummy-key")
    # HOME 隔离:不读用户真实 ~/.claude / ~/.metacodes(settings/agents/skills),保证可重复。
    # 两条血泪(2026-07-18)都在这一行:
    #   ① 必须无条件覆盖——os.environ 里 HOME 在 POSIX 恒存在,旧 setdefault 是 no-op
    #     (隔离从未生效,model_menu 用例把假 api_key 写进了用户真实 auth.json;Windows 的
    #      os.environ 常无 HOME,setdefault 恰好生效——同一行代码两平台两种行为)。
    #   ② 必须每次 run() 全新目录——共享静态目录会跨用例/跨套件积累 task/kg/transcript
    #     状态,产生顺序耦合的假失败(T37 的 kg 任务残留把 T27 的"无任务"前提打穿)。
    # 需要指定 HOME 的用例(e2e 播种凭证)走下方 env 参数显式覆盖;ephemeral home 由
    # run() 在 finally 里删除。
    ephemeral_home = None
    if not (env and env.get("HOME")):
        ephemeral_home = tempfile.mkdtemp(prefix="cc-tty-home-")
        full_env["HOME"] = ephemeral_home
    # CODEX_HOME 是绝对路径,不随 HOME 隔离:留着就会读宿主 Codex 的 skills,并拉起它
    # config.toml 里的 MCP server。要测它的用例经下方 env 参数显式给。
    full_env.pop("CODEX_HOME", None)
    # 每个用例的 HOME 都是临时目录(ephemeral 或用例自建/播种),会话会在里面自建并拉起
    # TinyKG 服务(kgd + tinykgd);它按设计常驻、不随会话退出,每个用例都会留一对孤儿进程
    # 占着 HOME(Windows 上因此删不掉)。默认关掉;真要测 KG 的用例经 env 参数传
    # METACODES_KG_AUTOSTART 覆盖,并自己负责停掉它拉起的服务。
    full_env["METACODES_KG_AUTOSTART"] = "0"
    full_env["METACODES_ERROR_REPORTS"] = "off"
    # A sign-in or key page opens through $BROWSER (core/auth.zig openBrowser).
    # Unconditionally a no-op here, as with HOME: a case must never open a
    # window on the machine running the suite. A case that checks which page
    # was opened passes its own recorder through env.
    full_env["BROWSER"] = "true"
    full_env["METACODES_TEST_HOOKS"] = "1"
    if env:
        for k, v in env.items():
            if v is None:
                full_env.pop(k, None)
            else:
                full_env[k] = v
    if IS_WINDOWS and full_env.get("HOME"):
        # Windows 侧 homeDir 走 USERPROFILE;与 HOME 指向同一隔离目录(env 显式覆盖后再算)。
        full_env["USERPROFILE"] = os.path.abspath(full_env["HOME"])
    return full_env, ephemeral_home


def _drive(key_events, write, cap, set_size, per_key_drain, signal_child=None, send_signal=None):
    """按 key_events 驱动(两后端共用)。write 收 bytes;set_size 收 (rows, cols)。"""
    # signal:stopcont is a POSIX-only regression hook that stops and continues
    # the child through the real PTY.
    for ev in key_events:
        if ev.startswith("type:"):
            text = ev[5:]
            for ch in text:
                write(ch.encode("utf-8"))
                cap.drain_settle(per_key_drain, QUIET_KEY, until=cap.key_settled)
        elif ev.startswith("key:"):
            name = ev[4:]
            write(SPECIAL.get(name, b""))
            cap.drain_settle(per_key_drain, QUIET_KEY, until=cap.key_settled)
        elif ev.startswith("resize-now:"):
            r2, c2 = ev[11:].split("x")
            set_size(int(r2), int(c2))
            cap.size = (int(r2), int(c2))
            if cap.resizes is not None:
                cap.resizes.append((len(cap.out), int(r2), int(c2)))
            cap.drain(0.02)
        elif ev.startswith("strictsleep:"):
            cap.drain(float(ev[12:]))
        elif ev.startswith("sleep:"):
            cap.drain_settle(float(ev[6:]), QUIET_SLEEP)
        elif ev.startswith("waitbytes:"):
            spec, _, t = ev[10:].rpartition(":")
            needle = spec.encode("latin-1", "ignore").decode("unicode_escape").encode("latin-1")
            if not cap.wait_bytes(needle, float(t)):
                raise AssertionError(f"waitbytes: {spec!r} not in the output within {t}s")
        elif ev.startswith("wait:"):
            pattern, _, t = ev[5:].rpartition(":")
            cap.wait_pattern(pattern, float(t))
        elif ev.startswith("waitline:"):
            text, _, t = ev[9:].rpartition(":")
            if not cap.wait_line(text, float(t)):
                # 前提没建立:当场失败并带上屏幕,而不是让后面的断言莫名其妙地挂。
                screen = "\n".join(cap._screen.line_text(r) for r in range(cap._screen.rows))
                raise AssertionError(f"waitline: no screen line equal to {text!r} within {t}s:\n{screen}")
        elif ev.startswith("resize:"):
            spec = ev[7:]
            r2, c2 = spec.split("x")
            set_size(int(r2), int(c2))
            cap.size = (int(r2), int(c2))
            if cap.resizes is not None:
                cap.resizes.append((len(cap.out), int(r2), int(c2)))
            cap.drain(0.2)
        elif ev.startswith("raw:"):
            write(ev[4:].encode("latin-1", "ignore").decode("unicode_escape").encode("latin-1"))
            cap.drain_settle(per_key_drain, QUIET_KEY, until=cap.key_settled)
        elif ev.startswith("select:"):
            text, _, t = ev[7:].rpartition(":")
            _drag_over(cap, write, text, float(t))
            cap.drain_settle(per_key_drain, QUIET_KEY)
        elif ev in ("signal:stopcont", "signal:stopcont:cooked"):
            if signal_child is None:
                raise RuntimeError("signal:stopcont is only supported by the POSIX PTY driver")
            signal_child(cooked=ev.endswith(":cooked"))
            cap.drain_settle(per_key_drain, QUIET_KEY)
        elif ev.startswith("signal:"):
            if send_signal is None:
                raise RuntimeError(f"{ev} is only supported by the POSIX PTY driver")
            send_signal(ev[7:])
            cap.drain_settle(per_key_drain, QUIET_KEY)


def _drag_over(cap, write, text, timeout):
    end = time.time() + timeout
    while not cap.screen_has(text):
        if time.time() >= end or cap.eof:
            raise AssertionError(f"select: {text!r} not on the screen within {timeout}s")
        cap._pump(0.1)
    sc = cap._screen
    row = sc.find_row(text)
    first = sc.line_text(row).index(text) + 1
    last = first + len(text) - 1
    asked = cap.out.count(b"\x1b[6n")
    write(f"\x1b[<0;{first};{row + 1}M".encode())
    while cap.out.count(b"\x1b[6n") == asked:
        if time.time() >= end or cap.eof:
            raise AssertionError("select: the program sent no cursor query after the press")
        cap._pump(0.05)
    cap.screen_has("")
    write(f"\x1b[{sc.row + 1};{sc.col + 1}R".encode())
    write(f"\x1b[<32;{last};{row + 1}M".encode())
    write(f"\x1b[<0;{last};{row + 1}m".encode())


def run(bin_path, key_events, term_size=(24, 80), env=None,
        startup_drain=0.8, per_key_drain=0.25, base_url="http://127.0.0.1:1/v1/messages",
        permission="bypassPermissions", cwd=None, extra_args=None, timeline=None, resizes=None,
        await_first_frame=True):
    """fork pty,设窗口,exec bin,按 key_events 喂键,返回合并原始字节流。

    base_url: 默认指死端口(连接立即 refused,probeModels/请求不 hang)——离线渲染测试用。
              打真实模型的 case(test_generating 等)传 base_url=None 用硬编码真端点。
    permission: --permission 模式(默认 bypassPermissions;"default" 测权限弹窗;None 不添加此参数)。
    cwd: 子进程工作目录(默认继承)。测权限弹窗时传隔离临时目录,避免项目 .claude/settings 污染。
    extra_args: 追加到命令行的参数(如 ["--provider", "metask", "--model", "GLM-5.3-Flash"])。
    timeline: 传一个 list,收到的每片字节记 (time.monotonic(), 累计字节数);配 arrival_time()
              断言"某段字节在某时刻之前已上屏"(POSIX;ConPTY 重合成流,时序不可断言)。
    resizes: 传一个 list,记起始尺寸和每个 resize:/resize-now: 落在输出流的位置 [(字节偏移, rows, cols)];
             交给 TTYAssert(resizes=) 按终端重排回放(否则整条流按最终尺寸回放,看不到重排)。
    await_first_frame: ConPTY 后端在处理第一个事件之前,先等界面画出第一帧输入框(至多 10s,等不到判失败);
             POSIX 后端没有这一步。程序不画界面(子命令、-p)或先停在启动器的提问上时传 False,
             由用例的第一个事件自己等该等的东西(wait:、strictsleep: 到程序退出)。

    key_events 元素(字符串):
      "type:文本"        逐 codepoint 写(模拟打字,每字单独 drain → 暴露逐帧 bug)
      "key:NAME"         SPECIAL[NAME]
      "sleep:N"          settle 睡眠:至多 N 秒,输出静默 QUIET_SLEEP 秒即提前返回
      "strictsleep:N"    睡满 N 秒(时序断言/否定断言窗口专用)
      "wait:PATTERN:N"   等屏幕出现 PATTERN,至多 N 秒(命中后短 settle;超时静默继续)
      "waitbytes:ESC:N"  等原始输出出现 ESC(\\xNN 转义)这段字节,至多 N 秒;命中即返回,超时抛
                         AssertionError(动画进行中按键等没有稳定屏幕文本的时刻)
      "waitline:TEXT:N"  等屏幕某一整行(去首尾空白)等于 TEXT,至多 N 秒;超时抛 AssertionError
                         (等命令输出用:回显行 `❯ !echo X` 含 X 但整行不等于 X)
      "resize:RxC"       运行中改窗口(触 SIGWINCH / ConPTY resize)
      "raw:..."          原样字节(用 \\xNN 转义)
      "select:TEXT:N"    左键拖过屏幕上第一处 TEXT(ASCII,SGR 鼠标报告),并按虚拟屏幕的光标应答
                         程序的 DSR 6n;N 秒内 TEXT 没上屏或程序没发查询则抛 AssertionError
      "resize-now:RxC"   改窗口后只收 20ms(resize: 收 0.2s):把 resize 塞进一个按键序列的字节之间
      "signal:stopcont"  POSIX-only: stop and continue the child process
      "signal:stopcont:cooked"  同上,停住期间把 pty 改回 canonical(像 shell 那样);SIGCONT 之后等到
                         程序把 pty 改出 canonical 才返回,WAIT_S 秒内没改则抛 AssertionError
      "signal:NAME"      POSIX-only: send SIGNAME (HUP, TERM, KILL) to the child;
                         "signal:HUP+0.02+HUP" sends several, sleeping the given seconds between
    """
    rows, cols = term_size
    # bin_path 转绝对路径:cwd 非 None 时子进程会 chdir,相对 bin_path 会失效。
    bin_path = os.path.abspath(bin_path)
    full_env, ephemeral_home = _build_env(base_url, env)
    try:
        if IS_WINDOWS:
            return _run_windows(bin_path, key_events, (rows, cols), full_env,
                                permission, base_url, cwd, startup_drain, per_key_drain, extra_args=extra_args,
                                resizes=resizes, await_first_frame=await_first_frame)
        return _run_posix(bin_path, key_events, (rows, cols), full_env,
                          permission, base_url, cwd, startup_drain, per_key_drain, extra_args=extra_args,
                          timeline=timeline, resizes=resizes)
    finally:
        # ephemeral home 无凭证(live 用例都显式传播种 HOME),删失败无害,尽力而为。
        if ephemeral_home:
            shutil.rmtree(ephemeral_home, ignore_errors=True)


def arrival_time(timeline, raw, needle, last=False):
    """run(timeline=...) 之后:needle 在 raw 里(首次;last=True 取末次)出现时,其末字节所在那片
    的到达时刻(time.monotonic())。没出现返回 None。"""
    idx = raw.rfind(needle) if last else raw.find(needle)
    if idx < 0:
        return None
    end = idx + len(needle)
    for t, size in timeline:
        if size >= end:
            return t
    return None


def reset_inherited_signals():
    import signal
    for sig in signal.valid_signals():
        if sig in (signal.SIGKILL, signal.SIGSTOP):
            continue
        try:
            signal.signal(sig, signal.SIG_DFL)
        except (OSError, ValueError):
            continue
    signal.pthread_sigmask(signal.SIG_SETMASK, [])


CHILD_EXEC_FAILED = 127
CHILD_DRAIN_S = 0.5


def exec_child(argv, env, cwd=None, before_exec=None):
    program = argv[0] if argv else ""
    try:
        os.environ.clear()
        os.environ.update(env)
        if cwd:
            os.chdir(cwd)
        reset_inherited_signals()
        if before_exec is not None:
            before_exec()
        os.execv(program, argv)
    except BaseException as failure:
        _exit_child(program, failure)


def _exit_child(program, failure):
    try:
        os.write(2, f"cannot start {program}: {failure}\n".encode("utf-8", "replace"))
        if not IS_WINDOWS:
            _drain_terminal(2)
    finally:
        os._exit(CHILD_EXEC_FAILED)


def _drain_terminal(fd):
    def ignore(signum, frame):
        pass
    signal.signal(signal.SIGALRM, ignore)
    signal.pthread_sigmask(signal.SIG_UNBLOCK, [signal.SIGALRM])
    signal.setitimer(signal.ITIMER_REAL, CHILD_DRAIN_S)
    try:
        termios.tcdrain(fd)
    except (termios.error, OSError):
        pass
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)


def _open_child_terminal(pid):
    name = subprocess.run(["ps", "-o", "tty=", "-p", str(pid)],
                          capture_output=True, text=True, check=True).stdout.strip()
    if not name or name in ("?", "??"):
        raise RuntimeError(f"child {pid} has no controlling terminal")
    return os.open("/dev/" + name, os.O_RDWR | os.O_NOCTTY)


def _set_canonical(terminal):
    """What a job-control shell may leave behind while the child is stopped:
    canonical input with signals, but no echo (so a test cannot mistake the
    line discipline's own echo for the application's redraw)."""
    attrs = termios.tcgetattr(terminal)
    attrs[0] |= termios.ICRNL
    attrs[3] |= termios.ICANON | termios.ISIG | termios.IEXTEN
    attrs[3] &= ~termios.ECHO
    termios.tcsetattr(terminal, termios.TCSANOW, attrs)


def _is_canonical(terminal):
    return bool(termios.tcgetattr(terminal)[3] & termios.ICANON)


def _run_posix(bin_path, key_events, term_size, full_env,
               permission, base_url, cwd, startup_drain, per_key_drain, extra_args=None, timeline=None,
               resizes=None):
    rows, cols = term_size
    argv = [bin_path] + (["--permission", permission] if permission else []) + list(extra_args or [])
    if base_url:
        # 死端口兜底:即便 NO_PROBE 失效,网络调用也立即 refused 不 hang。
        argv += ["--base-url", base_url]
    pid, fd = pty.fork()
    if pid == 0:
        # 子进程
        exec_child(argv, full_env, cwd)

    # 父进程
    try:
        _set_winsize(fd, rows, cols)
    except OSError:
        pass

    def read_once(slice_s):
        r, _, _ = select.select([fd], [], [], slice_s)
        if not r:
            return b""
        try:
            data = os.read(fd, 8192)
        except OSError:
            return None
        if not data:
            return None
        return data

    cap = _Capture(read_once, rows, cols, timeline, resizes)

    def write(b):
        pending = memoryview(b)
        stalled_since = time.monotonic()
        blocking = os.get_blocking(fd)
        os.set_blocking(fd, False)
        try:
            while pending and not cap.eof:
                try:
                    sent = os.write(fd, pending)
                except BlockingIOError:
                    sent = 0
                except OSError:
                    return
                if sent:
                    cap.note_written(sent)
                    pending = pending[sent:]
                    stalled_since = time.monotonic()
                    continue
                if time.monotonic() - stalled_since >= WAIT_S:
                    raise AssertionError(f"the program read none of the last {len(pending)} of {len(b)} bytes "
                                         f"written to its terminal within {WAIT_S}s")
                readable, _, _ = select.select([fd], [fd], [], 0.05)
                if readable:
                    cap._pump(0)
        finally:
            os.set_blocking(fd, blocking)

    def set_size(r2, c2):
        try:
            _set_winsize(fd, r2, c2)
        except OSError:
            pass

    def stop_continue(cooked=False):
        import signal
        os.kill(pid, signal.SIGSTOP)
        # Wait for the kernel's stopped status before delivering SIGCONT; this
        # keeps the regression deterministic even on a busy test host.
        stopped, status = os.waitpid(pid, os.WUNTRACED)
        if stopped != pid or not os.WIFSTOPPED(status):
            raise RuntimeError("child did not stop for signal:stopcont")
        if not cooked:
            os.kill(pid, signal.SIGCONT)
            return
        terminal = _open_child_terminal(pid)
        try:
            _set_canonical(terminal)
            os.kill(pid, signal.SIGCONT)
            deadline = time.monotonic() + WAIT_S
            while _is_canonical(terminal):
                if cap.eof or time.monotonic() >= deadline:
                    raise AssertionError(
                        f"the program left its terminal in canonical mode for {WAIT_S}s after SIGCONT")
                cap._pump(0.02)
        finally:
            os.close(terminal)

    def send_signal(spec):
        import signal
        # "HUP+0.02+HUP": names are sent, numbers are seconds slept between them
        # (two kills of one signal sent with no gap coalesce into one delivery).
        for token in spec.split("+"):
            try:
                time.sleep(float(token))
            except ValueError:
                os.kill(pid, getattr(signal, "SIG" + token))

    terminal_open = True
    try:
        cap.drain(startup_drain, until=cap.input_taken)
        _drive(key_events, write, cap, set_size, per_key_drain, signal_child=stop_continue, send_signal=send_signal)
        cap.finish()
        terminal_open = False
        _close(fd)
        if not _reap(pid, EXIT_GRACE):
            raise RuntimeError(f"终端关闭后 {EXIT_GRACE:.0f}s 子进程仍未退出(已 SIGKILL)")
        return bytes(cap.out)
    finally:
        if terminal_open:
            _close(fd)
        _kill_and_reap(pid)


def _close(fd):
    try:
        os.close(fd)
    except OSError:
        pass


def _kill_and_reap(pid):
    import signal
    try:
        if os.waitpid(pid, os.WNOHANG)[0] == 0:
            os.kill(pid, signal.SIGKILL)
            os.waitpid(pid, 0)
    except OSError:
        pass


def _reap(pid, timeout):
    """等子进程退出,至多 timeout 秒。超时 SIGKILL 回收并返回 False。"""
    import signal
    end = time.time() + timeout
    while True:
        try:
            done, _ = os.waitpid(pid, os.WNOHANG)
        except ChildProcessError:
            return True
        if done:
            return True
        if time.time() >= end:
            try:
                os.kill(pid, signal.SIGKILL)
                os.waitpid(pid, 0)
            except OSError:
                pass
            return False
        time.sleep(0.05)


def _stop_console(proc):
    try:
        if proc.terminate(force=True):
            return
        deadline = time.monotonic() + EXIT_GRACE
        while proc.isalive() and time.monotonic() < deadline:
            time.sleep(0.05)
    except Exception:  # noqa: BLE001
        pass


def _run_windows(bin_path, key_events, term_size, full_env,
                 permission, base_url, cwd, startup_drain, per_key_drain, extra_args=None, resizes=None,
                 await_first_frame=True):
    """ConPTY 后端。与 POSIX run() 相同的键序列/drain 语义,返回原始字节流(UTF-8)。

    走 pywinpty 高层 PtyProcess(argv 列表 + env dict,它负责 which/cmdline/env 块拼装
    ——裸 PTY.spawn 的 cmdline 约定是"前导空格 + 不含 argv0",手拼极易踩坑,实测踩过)。
    其 fileobj 是本机 socket,Windows 上可 select → 非阻塞 drain 收原始 bytes。
    """
    import select as _select
    from winpty.ptyprocess import PtyProcess  # 延迟 import:POSIX 环境无此依赖

    rows, cols = term_size
    argv = [bin_path] + (["--permission", permission] if permission else []) + list(extra_args or [])
    if base_url:
        argv += ["--base-url", base_url]

    proc = PtyProcess.spawn(argv, cwd=(cwd or None), env=full_env, dimensions=(rows, cols))
    try:
        sock = proc.fileobj
        kfilter = _KeepaliveFilter()

        def read_once(slice_s):
            r, _, _ = _select.select([sock], [], [], slice_s)
            if not r:
                return b""
            try:
                data = sock.recv(8192)
            except OSError:
                return None
            if not data:
                return None
            return kfilter.feed(data)  # 整片是 keepalive 时返回 b"" → 不算新字节,不打破静默

        cap = _Capture(read_once, rows, cols, resizes=resizes)

        def write(b):
            # PtyProcess.write 收 str(内部 utf-8 编码)。type: 的 CJK 字节按 utf-8 还原;
            # SPECIAL/raw 是 ASCII/ESC 字节,latin-1 兜底。
            try:
                s = b.decode("utf-8")
            except UnicodeDecodeError:
                s = b.decode("latin-1")
            try:
                proc.write(s)
            except Exception:  # noqa: BLE001
                pass

        def set_size(r2, c2):
            try:
                proc.setwinsize(r2, c2)
            except Exception:  # noqa: BLE001
                pass

        cap.drain(startup_drain)
        # ConPTY + debug 二进制启动明显慢于 POSIX(实测首帧 ~2-3s):固定 startup_drain 会
        # 抓到 0 字节假失败。自适应:未见首个完整帧(show-cursor 标记)就继续等,上限 FIRST_FRAME_S。
        # renderFrameInner 每画完一帧输入框都发 ESC[?25h,而欢迎横幅(也含 `╭`)在进 raw
        # 模式之前就打印,不能当就绪信号。
        if await_first_frame:
            deadline = time.time() + FIRST_FRAME_S
            while b"\x1b[?25h" not in cap.out and time.time() < deadline:
                cap.drain(0.3)
            if b"\x1b[?25h" not in cap.out:
                raise AssertionError(f"TUI 首帧在 {FIRST_FRAME_S:g}s 内未出现(可能被网络/MCP/KG 初始化阻塞)")
        # 键间 drain 同理放宽下限(0.25s 在 ConPTY 下常抓不到该键引发的重画)。
        _drive(key_events, write, cap, set_size, max(per_key_drain, 0.4))

        cap.finish()
        cap.out.extend(kfilter.flush())
        return bytes(cap.out)
    finally:
        _stop_console(proc)
