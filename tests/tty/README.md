# metacodes 系统化 TTY 测试框架

把 RenderRegion(底部锚定输入框)emit 的 ANSI 字节流**回放成虚拟屏幕网格**,
从而像人眼一样断言 TUI 布局/光标/钉底,自动发现渲染 bug(跳动/错位/残留/resize 不生效)。

**不打真实模型、零 token**:打字阶段不提交;提交类用例只用本地命令(`/help`/`/exit`)。
用 Python 标准库(`pty`/`os`/`select`/`termios`),macOS 自带 python3 即可。

## 跑法

```bash
# 先编译,再跑(独立 runner,不经 zig build —— PTY 在 build-runner 下时序不稳)
zig build dev
zig build runner        # `feedback reproduce` 等内核子命令由同目录的 metacodes-runner 执行
zig build test:harness  # e2e cases that need mock_mcp_server/replay_server
TTY_SKIP_MODEL=1 python3 tests/tty/run_tty_tests.py --bin zig-out/bin/metacodes-debug
# 按域过滤(见 tests/tty/domains.json;逗号分隔,空值/未设 = 全量;与 --shard/--jobs 兼容):
TTY_SKIP_MODEL=1 python3 tests/tty/run_tty_tests.py --bin zig-out/bin/metacodes-debug --domains mcp,smoke
# 单跑某用例 + dump(-k 是纯子串过滤,匹配 `文件名.函数名`):
python3 tests/tty/run_tty_tests.py --bin zig-out/bin/metacodes-debug -k T07 -v
```
退出码:0 全过 / 1 有失败(打印期望 vs 实际屏幕 diff)/ 2 环境错误。

**本机并行**(#588):套件几乎全部时间在等屏幕静默,不是在算;`--jobs N` 在本机同时跑 N 片,
按完成顺序打印每条结果,最后合并成一份汇总(退出码同上):

```bash
TTY_SKIP_MODEL=1 python3 tests/tty/run_tty_tests.py --bin zig-out/bin/metacodes-debug --jobs 3
```

- 分片与 CI 相同(`select_shard`,见下);每片是一个子进程,完整输出写在临时目录 `tty-jobs-*`
  里,开头打印路径,有失败时保留。可与 `-k` 同用,不能与 `--shard` 同用。
- 占用本机固定资源的用例(固定端口、固定路径)用 `tty_driver.runs_alone("占的是什么")` 标记,
  `--jobs` 把它们留到并行阶段之后单独逐个跑;现有的是 `test_login` 里断言 OAuth 回调端口
  1455/1457 的两条。用例的临时目录(`case_tmpdir`)、HOME(`run()` 的临时 HOME)和 mock server
  端口(绑 0)本来就各用各的,不用标。新用例要用固定端口或固定路径,就标上它。
- 每条用例有时限:`--jobs` 下默认 300s(`--case-timeout S` 可改;串行默认不限,与以前一样)。
  POSIX 上到点打断该用例、杀掉它起的程序、判失败,接着跑下一条;打断不了的,父进程再等 60s
  杀掉整片,它跑着的和没跑的用例都判失败。一个挂死的用例(#569)拖不住整个套件。
- 断言 pty 时序的用例在多片同时跑时也要稳;某条只在 `--jobs` 下失败,先单独重跑它
  (`-k`)确认,再当作时序脆弱的用例修。

`TTY_SKIP_MODEL=1` 是离线跑法:打真实模型的用例(`test_e2e_*`、`test_generating`、
`test_slash_menu` 的 T17/T19)经 `e2e_helpers.require_model()` 报 skip,不计为通过。

**继承来的信号设置**:POSIX 上被测程序在 exec 之前,所有信号恢复默认处理、信号屏蔽字清空
(`tty_driver.reset_inherited_signals`;`_run_posix` 和用例里自己 `pty.fork` 的 `_cli` 都经
`tty_driver.exec_child` 调它),和从一个登录 shell 里启动一样。`exec_child` 在子进程里的任何失败
(设环境、切目录、用例的 `before_exec`、exec 本身)都把错误写进 pty 并以 127 退出,不回到测试框架里
继续跑;父进程从输出里能看到 `cannot start …` 这行。套件因此不随启动它的环境变:`nohup` 或某些 agent 起的命令继承到
被忽略的 SIGHUP,metacodes 照 `nohup` 的语义不装处理器,关掉终端后它不退出,用例等满 15 秒才失败;
继承到被屏蔽的 SIGCONT,程序收不到它,`fg` 之后终端留在 canonical 模式,输入框是空的。Python 自己
在启动时忽略的 SIGPIPE、SIGXFSZ 也一并恢复默认。Windows 的 ConPTY 后端没有可继承的信号设置,不受影响。
不经 pty 的 `subprocess.Popen`(如 `test_feedback` 的 Ctrl+C 用例)没有这层复位,所以 runner 启动时先把
继承来的被忽略的 SIGINT 改回默认(换成 Python 的 `default_int_handler`,runner 自己的 Ctrl+C 仍是
KeyboardInterrupt),之后起的子进程都继承默认。runner 只复位 SIGINT,其他被继承的处置原样保留;要忽略
其他信号的用例自己显式设置忽略(`test_run_lease` 的 `nohup` 用例即如此)。

自检在 `cases/test_pty_driver.py`(另有一条在 `cases/test_custom_providers.py`,查两个 `_cli`):
它们自己起一个忽略并屏蔽了一批信号的 Python 进程,再从里面跑驱动,平时的环境下就能跑:

```bash
python3 tests/tty/run_tty_tests.py --bin zig-out/bin/metacodes-debug -k the_runner_inherited
```

要模拟继承来的信号处置,用同样的办法包一层(这里是忽略 SIGINT、屏蔽 SIGCONT)。runner 把 SIGINT 改回默认后,
`test_feedback` 的 Ctrl+C 用例照样通过:

```bash
python3 -c 'import os, signal, sys
signal.signal(signal.SIGINT, signal.SIG_IGN)
signal.pthread_sigmask(signal.SIG_BLOCK, [signal.SIGCONT])
os.execvp(sys.argv[1], sys.argv[1:])' \
  python3 tests/tty/run_tty_tests.py --bin zig-out/bin/metacodes-debug -k test_ctrl_c_while_reproduce
```

**CI**:`.github/workflows/ci.yml` 的 `TTY (Linux)` 按上面的命令跑离线全套;`TTY (Windows)`
跑 `zig build windows:tty -Dtarget=x86_64-windows-gnu`(ConPTY,需 `pip install pywinpty`)。
在此之前套件不在任何 workflow 里,12 个 agent 树用例挂了几周没人发现(#218、#222)。
两者都按 `TTY_SHARD=K/N` 拆到多台 runner(Linux 3 片、Windows 8 片),`TTY (Linux)` /
`TTY (Windows)` 是汇总各片结果的 result job(doc/CI_DESIGN.md §4)。本地复现某一片:

```bash
python3 tests/tty/run_tty_tests.py --bin zig-out/bin/metacodes-debug --shard 2/3
```

**覆盖率映射**:`coverage.json` 记录每个用例文件实际执行到的仓库源码文件,CI 的 `scripts/ci_scope.py`
据此只跑执行过被改文件的用例文件(`--cases`/`TTY_CASES`,逗号分隔,与 `--domains` 取并集;
规则见 doc/CI_DESIGN.md §2)。main 的 nightly 用 `TTY coverage map` job 重新采集并上传为
`tty-coverage-map` artifact;刷新时把它提交成 `coverage.json`。本地采集(仅 Linux,需要 addr2line):

```bash
zig build dev runner test:harness -Dtty-coverage
python3 tests/tty/coverage.py collect --bin zig-out/bin/metacodes-debug --jobs 4
```

## 结构

- `screen.py` —— 加载 `apps/cli/tui-rs/tests/support/screen.py`(Rust TUI 的屏幕回放测试也用它)。终端模拟器:最小 ANSI 解释器(CSI A/C/G/K/H/m + \r\n 底部上滚)
  → 虚拟 grid + 光标 + SGR border_class;`char_width` 读 `terminal_width.py`,即 `scripts/gen_char_width.py`
  从 Unicode 数据生成的终端宽度表(零宽字符挂在前一格上),不照抄 TUI 自己的估算(`apps/cli/src/repl/tui/term.zig`)。
  它的 Zig 移植 `apps/cli/tests/component/vterm.zig` 给组件测试用(不起 pty)。两者由 golden 向量钉成同一行为:
  `vterm_parity.py` 用 screen.py 回放一组固定字节流(手写语义用例 + 固定 seed 随机流)写出
  `tests/fixtures/vterm/screen_parity.jsonl`,`cases/test_vterm_parity.py` 检查它仍是 screen.py 的答案,
  `apps/cli/tests/component/vterm_test.zig` 让 Zig 移植逐 cell 重放同一份。改了 screen.py 的语义就跑
  `python tests/tty/vterm_parity.py --write` 并让 vterm.zig 跟上。
- `tty_driver.py` —— `run(bin, key_events, term_size)`:fork pty + TIOCSWINSZ + 键名映射
  (`type:文本`/`key:shift_enter|backspace|left|right|shift_tab|ctrl_u|enter`/`sleep:N`/
  `strictsleep:N`/`wait:PATTERN:N`/`waitbytes:ESC:N`/`resize:RxC`/`resize-now:RxC`)。锁 `FORCE_COLOR=1` 让 accent/warn SGR 稳定可断言;
  默认 `METACODES_NO_STARTUP_ANIMATION=1` 关掉启动动画(布局类用例断言的是它之后的画面),
  `test_startup_splash` 经 env 参数传 `None` 打开。
  默认还设 `METACODES_NO_TERMINAL_SETUP_OFFER=1`:启动器在 Apple Terminal 和 VS Code 里会问一次
  要不要设置终端,默认选项是设置(回车即改),而用例的 `TERM_PROGRAM` 常常继承自跑套件的那个终端;
  不关掉,用例的第一个回车就会去改这台机器的终端设置。要测这个询问的用例(`test_terminal_setup_offer`)
  经 env 参数传 `None` 打开,并且只用临时目录里的 VS Code 配置(`VSCODE_APPDATA`),不碰 Apple Terminal。
  **首帧(ConPTY)**:ConPTY 后端在处理第一个事件之前,先等界面画出第一帧输入框(`ESC[?25h`),至多 10s,
  等不到就判该用例失败;POSIX 后端没有这一步。程序不画界面(子命令、`-p`)或先停在启动器的提问上时,
  用例给 `run(..., await_first_frame=False)`,由第一个事件自己等:`wait:` 等提问出现,`strictsleep:N` 等到
  程序退出(读到 EOF 就返回,N 只是上限)。默认是等;只有 `test_terminal_setup_offer` 里先遇到提问或跑子命令的
  那几处、和 `test_pty_driver` 里测这个开关的一条传了 False。开关是显式参数而不是“第一个事件是 `wait:` 就不等”:
  现有用例几乎都以 `READY`(一个 `wait:`)开头,按事件猜会把它们的首帧检查一起去掉。
  用例怎么结束,ConPTY 后端都会停掉它起的程序:正常返回、首帧超时、某个事件判用例失败、被打断,走的是同一处清理
  (`_stop_console`),和 POSIX 后端结束时杀掉并回收子进程是一回事。
  **等待语义(事件+上限结合)**:`sleep:N` 是 settle 睡眠——至多 N 秒,输出流静默 0.8s 即提前返回
  (生成/工具执行期 spinner 每 100ms 重画,流不静默 → 静默 ⇔ turn 结束/等输入,N 只是最坏兜底);
  逐帧时序断言、"N 秒内不出现 X"类否定窗口必须用 `strictsleep:N`(睡满);已知等待内容时用
  `wait:PATTERN:N`(等屏幕出现 PATTERN,命中后短 settle 防半帧)。两后端(POSIX pty/ConPTY)
  共享同一份 `_Capture` 实现,平台差异只在"读一片字节"原语内。
  **输入事件(POSIX)**:驱动给程序设 `METACODES_TTY_INPUT_MARKS=1`,程序的输入循环(空闲输入框、
  生成期 watcher)每次要阻塞等下一个键、且没有待画的帧、也不在等 resize 稳定后的重画或光标位置应答时,
  写一个 `ESC ] 7717 ; input-taken ; N ; ROWS ; COLS BEL`,N 是它从终端读走或丢弃的输入字节数,
  ROWS×COLS 是它画这一帧时量到的尺寸。驱动把这个标记从输出里剔掉,只记下位置、N 和尺寸,尺寸与
  驱动当前设的终端尺寸不同的标记不算数(程序还没看到最近一次 resize):
  按键后等到"N 追上已写字节数"(且距上次写入至少 `KEY_GAP`,低于程序的粘贴判定间隔会被当成粘贴)、
  启动时等第一个标记、`wait:` 命中后等命中之后的下一个标记、收尾时等收尾开始后追上输入的标记,
  任一成立就往下走;原来的静默阈值和上限只在标记不来时(对话框等没发标记的读键循环、进程退出)
  兜底,所以最坏和以前一样慢。ConPTY 会重合成输出,标记和画面的先后不可靠,Windows 不开。
  **收尾**也只有一份(`_Capture.finish`):最后一个事件之后收到输出静默 0.6s 为止(上限 6s),
  只为收齐已在路上的字节。断言哪一刻的画面由用例的事件写明——#220 之前 POSIX 固定收 0.5s、
  ConPTY 等静默,同一用例在两个平台上断言的是不同时刻。POSIX 关掉终端后至多等子进程 15s,
  不退出就 SIGKILL 并判该用例失败(以前无超时 `waitpid`,会挂死整个 runner)。
  POSIX **写入**时一直读程序的输出:macOS 的 pty 每个方向只缓冲约 1 KiB,程序在读输入之前先写出
  更多时,只写不读的驱动和它会互相等、永远卡住(#569);程序 `WAIT_S`(20s)内一个字节也不读,
  该用例失败。用例出错或被打断时(收尾、等子进程退出的时候也算),驱动先关掉终端,再杀掉并回收
  程序(终端开着时,macOS 上输出没被读走的程序退不干净),然后把异常交出去。
- `asserts.py` —— 切帧(`ESC[?25l`..`ESC[?25h` 光标对)+ `TTYAssert`
  (box_at_bottom/single_box/no_jitter/input_echo/border_class/footer_mode/box_height/clean_exit/...)。
- **resize 回放**:默认整条流按最终尺寸回放,看不到 resize 那一刻终端对旧画面做了什么。
  `run(..., resizes=lst)` 记下起始尺寸和每个 `resize:` 落在输出流的字节偏移,
  `TTYAssert(raw, resizes=lst)` 从起始尺寸回放、在同一偏移调 `Screen.resize`:默认按现代终端
  (iTerm2、Terminal.app、kitty、xterm.js、tmux……)把软折的行拼成逻辑行再按新宽度重排,
  `reflow=False` 是 xterm / GNU screen 式裁剪;`autowrap=True` 让比终端宽的行在画的那一刻就折行。
  Windows 上忽略:resize 后 ConPTY 的 conhost 自己重画整屏;它裁剪、不重排已显示的行,
  metacodes 在 Windows 上也就按裁剪终端爬行(`term.reflowFromEnv`)。
- `cases/*.py` —— T01-T13 用例(每个 `def test_*(bin_path)`)。用例自建的临时目录(工作目录、
  指定的 HOME)用 `tty_driver.case_tmpdir(prefix)`,runner 在每个用例结束后删,失败也删;
  缺依赖(replay_server、mock_mcp_server)时 `raise SkipTest`,不要 `return`。
- `run_tty_tests.py` —— 收集 cases、跑、屏幕 diff、汇总;`--shard K/N` 跑一片,`--jobs N` 在本机
  并行跑 N 片并合并结果(`cases/test_runner_shards.py` 钉死分片与合并:每条用例恰好跑一次、计一次)。

## 用例(对齐 Claude Code 布局/交互)

| 用例 | 抓什么 |
|------|--------|
| T01 空框布局 | 四行框(╭/❯/╰/footer)、footer 文案、初始光标 col=2 |
| T02 ASCII 回显 | 字符回显 + 光标跟随 |
| T03 中文回显 | CJK 宽度(2 列/字)+ 光标列正确 |
| T04 退格+左右 | UTF-8 边界删除/移动 |
| T05 Shift+Enter 多行 | 框增高、跨行光标定位 |
| T06 窄终端软折 | 长行不冲破边框 |
| T07 无跳动(核心) | 框顶行号逐帧恒定(回归点:cursor_row 回顶) |
| T08 shift+tab 切模式 | footer (mode) + plan 边框变黄 |
| T09 Ctrl+U 清行 | 框缩回单行、无残留 |
| T10 提交本地命令 | 框清→/help 输出→新框回底部 |
| T11 退出清理 | 无残留边框、show cursor、Goodbye |
| T12 resize 自适应 | SIGWINCH → 框自动变宽(不按键) |
| T13 提交回显 | 提交后用户输入留在 scrollback(❯ 行) |
| T43/T44/T48/T49 缩窄不叠框 | 空闲框 100→60 列分四步缩窄:重排终端里只剩一个框(上方无旧横线、下方无旧 footer);裁剪终端(`XTERM_VERSION`,或启动探测里 XTVERSION 答 `XTerm(…)`、DA2 答 PuTTY 的 `0;136;0`)里框上方一行不丢 |
| T50 拖动不漂框 | 满屏(8 行,banner 加框就超过一屏)时空闲框先缩 1 列、再每步 2 列连缩 6 次(间隔远小于停稳等待):框在第一下就擦掉、停稳后只画一次,回到原来的行,滚动历史里没有横线(POSIX;ConPTY 无 SIGWINCH,跳过) |
| T51-T53 kitty 问光标位置 | kitty(`KITTY_WINDOW_ID`)里改宽度后程序问一次 `CSI 6n`:应答和等应答时敲的键一起到,应答不进输入框、键不丢,只剩一个框(T51);不回答时等 200 ms 照常擦框、停稳后画回(T52);别的终端不问(T53)(POSIX;ConPTY 无 SIGWINCH,跳过) |
| startup_splash | 启动动画原地重绘、定格字标在 banner 上方且只用 Metask Lab 的字母、任意键跳过且这个键进输入框、启动期间(动画中、动画后 App.init 还在等、不播动画时)敲的键按序进输入框、env/config 开关、窄终端不播(帧字节类断言 Windows 跳过:ConPTY 重编码) |
| thinking_display 思考显示 | 回答前的思考在底部活区里暗色滚动(只留最后 3 行),回答或工具调用一开始收成一行暗字 `✻ Thought for Ns`,思考正文不进滚动区;思考、工具、再思考各留一行;只思考不回答也留一行;思考中断流重发:摘要、作废提示、重发那次的摘要和回答依次出现;Ctrl+X Ctrl+O 的对话记录里有思考全文;离线(slow mock server) |
| startup_suggestion | 启动建议的 `git log` 卡住(工作目录的 `.git/HEAD` 是没人写的 FIFO)时首个输入框 1.5 s 内出来、不出建议;一次提交的仓库照常出 `suggestion: explain or improve <文件>`;80 列下整行放不下时只留文件名,文件名还放不下就截断加 `…`,不折到第二行;中文路径按原文显示、按列宽截断,不出八进制转义;git 仍加引号的路径(名字里有制表符等)也只留文件名,不切开转义(POSIX) |
| e2e_metask_device(真模型) | Metask 设备码登录(程序化确认)→ 经网关请求真实模型 → 本地账本每请求带 X-Metask-Request-Id → `scripts/metask_reconcile.py` 与网关 /v1/usage 对账零差异;需 METASK_WEB_SESSION_TOKEN、METASK_SITE_URL、METASK_MODELS |
| phase_ownership 阶段拥有 widget(#330) | 回复里打开的 agent 列表(`↓ to manage`)与 `?` help 不进入下一次提示:列表不吞下一次输入(#298 的症状),空闲 footer 不被 help 盖住;离线(slow mock server) |
| redraw_coalesce 重画合并窗口(#328) | 突发流每行到齐且有序、帧数 < 行数/2;静默等待里 spinner 仍在动;回复中突发打字每键回显、帧数 < 键数/2;突发流中 resize、每步 2 列的连续拖动都只剩一个框、流出的行一行不少;中断后提示符回来、已流出的文本完整;突发后立刻 `/exit` 干净;WebSearch 结果行在卡离场前上屏。帧数断言只在 POSIX(ConPTY 重编码) |
| keyboard_probe 键盘协议探测 | 认不出的终端启动时被问 `CSI ? u` + DA1(驱动按场景应答):答了 Kitty flags → 发 `\x1b[>1u`、多行提示 shift+⏎;只答 DA1 / 不答 → 不发、提示 \+⏎;应答之间夹着的提前敲的键回放进输入框;迟到的应答(DA1、Kitty、OSC 11)不漏成字符,其中的 Kitty 应答(启动期间到的、输入框里到的)补发 `\x1b[>1u`、提示跟着变 shift+⏎,`/exit` 和崩溃时照样关;deny-list / tmux / `METACODES_NO_PROBE` / `METACODES_NO_KEYBOARD_ENHANCEMENT` 不问(#327;POSIX,Windows console 不探测);`METACODES_NO_KEYBOARD_ENHANCEMENT` 在认得出的终端里也不发 `\x1b[>1u`、`\x1b[>4;2m`,退出时也不发关闭序列 |
| terminal_compat 页脚跟着终端设置走 | 多行草稿时的页脚取启动时记下的换行键:Apple Terminal、认不出的终端、tmux 里是 ctrl + j,`METACODES_NO_PROBE` 下是 `\ + ⏎`;VS Code(临时 `VSCODE_APPDATA`)没绑定时是兜底键(macOS 上 ctrl + j,Windows 和 Linux 上 `\ + ⏎`),`keybindings.json` 里有绑定就是 shift + ⏎;`/terminal-setup` 之后当场变成 shift + ⏎,`/terminal-setup restore` 之后变回兜底键。这三条在 Windows 上同样跑:驱动只往 ConPTY 写 VT 字节,没有一条键记录打出过字,内置界面的页脚就取启动时记下的换行键,不是恒为 shift + ⏎(同 `test_newline_hint_per_terminal`,它一直在 Windows 上跑,用同样的 `a\` 加回车把草稿打成两行并断言页脚) |
| terminal_setup_offer 启动器的终端设置询问 | VS Code(临时 `VSCODE_APPDATA`)里第一次启动问一次:答 1 或直接回车 → `keybindings.json` 多出绑定、`offer.json` 记 yes、随后的页脚是 shift + ⏎、第二次不问;答 3 → 文件不变、记 never、页脚仍是没绑定时的键(macOS 上 ctrl + j,Windows 和 Linux 上 `\ + ⏎`)、不再问;答 2 或在提问时关掉终端 → 记 later,再问一次后不再问;被拒绝(已有别的 Shift+Enter 绑定)→ 原样打印说明、不再问;SSH、`TERM=dumb`、`METACODES_NO_PROBE`、`METACODES_NO_TERMINAL_SETUP_OFFER`、子命令、`-p`/`--print`、任一标准流不是终端 → 不问,输出和关掉询问时一样,什么都不写;答完之后输入框是空的(回答的行尾没有漏进草稿);手动 `/terminal-setup` 之后不问,`--restore` 记 never,`--ask-again` 之后重新问;带 `tui_stub` 时交给新界面的 `METACODES_TUI_NEWLINE` 是设置后的状态。页脚的两条断言在 Windows 上同样成立:驱动只往 ConPTY 写 VT 字节,没有一条键记录打出过字,内置界面的页脚就取启动时记下的换行键(同 `test_newline_hint_per_terminal`) |
| T45-T47 resize 打断按键 | ESC、resize、`[A` 在一次 ESC 等待内先后到达:反向搜索不被取消、transcript viewer 不被关掉,`[A` 不漏进输入框(#340);单按 Esc 不等下一个键就关 viewer(POSIX;ConPTY 无 SIGWINCH,T45/T46 跳过) |

## 已发现并修复的 bug
- **输入框跳动**(T07):回顶用 `prev_rows`(总行数)而非 `cursor_row`(光标实际行)→ 逐帧上漂。
- **resize 不生效**(T12):无 SIGWINCH handler,要按键才刷新 → 装 handler + poll 循环。
- **提交后用户输入消失**(T13):commit 只清框不回显 → 加 `❯ <输入>` 回显到 scrollback。
- **缩窄窗口后横线和 footer 越叠越多**(T43,`test_wrap_resize` 的 T13/T14/T15):终端把画满一行的
  横线重排成两行,回顶仍按画的时候的行数爬 → 停在旧框里,上方留旧横线、下方留旧 footer(生成期留旧
  spinner 行,对话框叠第二份)→ 每帧记下光标上方各行宽度,按现在的宽度数行回顶(`tui/reflow.zig`),
  回顶后 ED 0 清到屏底;xterm/GNU screen/Linux 控制台不重排,仍按画的时候的行数(T44)。
- **来回拖窗口边界后横线越积越多**(T50,#950):满屏时 Terminal.app、tmux 按屏底重排,被 ED 0
  清过的行也算内容;两帧之间缩了 2 列以上,新框比旧框矮 2 行、又从旧框顶画起,每次上漂 2 行,到屏顶后
  横线(tmux 里是整份旧框)进了滚动历史 → SIGWINCH 经自唤醒管道当场叫醒读键循环,宽度一变先擦框,
  尺寸停稳 300 ms 再画一次。`screen.py` 重排时保留写过又被擦掉的行,模型才看得出这种漂移。
- **kitty 里改窄后,旧框的上横线和提示行留在新框上面**(T51-T53,#953):kitty 0.51.1 重排时,光标下面的行
  一溢出到滚动历史,光标就比它所在的行低(`kitty/resize.c` 记下光标的行号,之后滚屏不修正),往上爬会停在旧框中间
  → kitty 里改尺寸后先问光标位置,光标下面剩的行比框在光标下的行少,就把差额加进上爬的行数。`screen.py` 不模拟
  kitty 的这个行为,TTY 只测接线;重排本身在组件测试 `kitty_cursor_test.zig` 里用 vterm 的 `resizeLikeKitty` 测。
- (澄清)中文 `�` 是旧 pty_probe 逐字节 write 拆断 UTF-8 所致,非 cc-zig bug。

新增/改渲染逻辑后,跑本框架 + 真机确认。渲染架构见 `doc/TUI_STATE_ARCHITECTURE.md`。
