"""离线慢速 mock SSE 服务器:给需要"宽生成窗口"的 tty 测试用(如 Ctrl+B 转后台——必须在
某个 turn 执行期间注入按键)。真模型时序不可控、e2e 会 Skip;本 mock 把 turn 拉长成确定性窗口。

用法:
    from slow_mock_server import SlowMockServer
    with SlowMockServer(turns=[...]) as srv:
        raw = run(bin, [...], base_url=srv.url)

每个 turn 是一段已就绪的 SSE 文本(含 message_start..message_stop)。服务器按连接顺序逐 turn 回放;
turn 文本里可用 {"__delay__": 0.5} 之外——简单起见,turn 文本直接是完整 SSE bytes,调用方自己拼延迟。
A turn can also be an `HttpError`: that request is answered with its status and JSON body
instead of a stream (a rejected key, an empty balance).
"""
import http.server
import json
import socketserver
import threading
import time


class HttpError:
    """A turn answered with HTTP `status` and the JSON `payload` instead of a stream."""

    def __init__(self, status, payload):
        self.status = status
        self.body = json.dumps(payload).encode()


# 一段"慢吐 N 个 text chunk(每块 delay 秒)后发一个 tool_use(stop_reason=tool_use)"的 SSE。
# 用于 turn1:制造宽窗口让测试注入 Ctrl+B,且以 tool_use 收尾 → 会进 turn2(turn2 起点被转后台拦截)。
def slow_text_then_tooluse(n_chunks=15, delay=0.5, tool="Read", tool_input='{"file_path":"/tmp/bgtest_file.txt"}'):
    parts = [
        b'data: {"type":"message_start","message":{"id":"m1","role":"assistant","model":"x","usage":{"input_tokens":1,"output_tokens":1}}}\n\n',
        b'data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\n',
    ]
    for i in range(n_chunks):
        parts.append((b'__DELAY__%f\n' % delay))
        parts.append(('data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"tok%d "}}\n\n' % i).encode())
    parts += [
        b'data: {"type":"content_block_stop","index":0}\n\n',
        ('data: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"t1","name":"%s","input":{}}}\n\n' % tool).encode(),
        ('data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":%s}}\n\n' % _json_str(tool_input)).encode(),
        b'data: {"type":"content_block_stop","index":1}\n\n',
        b'data: {"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":5}}\n\n',
        b'data: {"type":"message_stop"}\n\n',
    ]
    return b''.join(parts)


def slow_text_then_end(n_chunks=14, delay=0.4):
    """慢吐 N 个 text chunk(每块 delay 秒)后以 end_turn 收尾(单 turn 干净结束)。
    用于需要"宽生成窗口然后确定性停下"的 tty 测试(如生成期反复 Ctrl+O → 停止后查幂等)。
    无 tool_use → 不进 turn2、不依赖文件,整条流就是一次生成到结束。"""
    parts = [
        b'data: {"type":"message_start","message":{"id":"m1","role":"assistant","model":"x","usage":{"input_tokens":1,"output_tokens":1}}}\n\n',
        b'data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\n',
    ]
    for i in range(n_chunks):
        parts.append((b'__DELAY__%f\n' % delay))
        parts.append(('data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"tok%d "}}\n\n' % i).encode())
    parts += [
        b'data: {"type":"content_block_stop","index":0}\n\n',
        b'data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":5}}\n\n',
        b'data: {"type":"message_stop"}\n\n',
    ]
    return b''.join(parts)


def slow_websearch_subrequest(delay=0.5, n_delay=14, title="AI News Today", url="https://example.com"):
    """WebSearch 工具的**隔离子请求** turn(web_search.zig execute → client.sendMessageStreamFull)。
    server_tool_use(web_search)→ [慢:n_delay×delay 秒空窗,期间 `⏺ Web Search` 进度卡常驻底部固定区]→
    web_search_tool_result(含一条 title/url)→ 模型摘要 text → end_turn。
    用于"生成期有进度卡时按住 Ctrl+O"的 tty 复现:慢窗口让卡停在屏上,期间注入 Ctrl+O burst。"""
    p = [
        b'data: {"type":"message_start","message":{"id":"ws","role":"assistant","model":"x","usage":{"input_tokens":1,"output_tokens":1}}}\n\n',
        b'data: {"type":"content_block_start","index":0,"content_block":{"type":"server_tool_use","id":"srv_1","name":"web_search","input":{}}}\n\n',
        b'data: {"type":"content_block_stop","index":0}\n\n',
    ]
    for _ in range(n_delay):
        p.append(b'__DELAY__%f\n' % delay)
    p += [
        ('data: {"type":"content_block_start","index":1,"content_block":{"type":"web_search_tool_result","tool_use_id":"srv_1","content":[{"type":"web_search_result","title":"%s","url":"%s"}]}}\n\n' % (title, url)).encode(),
        b'data: {"type":"content_block_stop","index":1}\n\n',
        b'data: {"type":"content_block_start","index":2,"content_block":{"type":"text","text":""}}\n\n',
        b'data: {"type":"content_block_delta","index":2,"delta":{"type":"text_delta","text":"AI news summary."}}\n\n',
        b'data: {"type":"content_block_stop","index":2}\n\n',
        b'data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":5}}\n\n',
        b'data: {"type":"message_stop"}\n\n',
    ]
    return b''.join(p)


def simple_text(text="SHOULD_NOT_REACH"):
    return (
        b'data: {"type":"message_start","message":{"id":"m2","role":"assistant","model":"x","usage":{"input_tokens":1,"output_tokens":1}}}\n\n'
        b'data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\n'
        + ('data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"%s"}}\n\n' % text).encode()
        + b'data: {"type":"content_block_stop","index":0}\n\n'
        b'data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":1}}\n\n'
        b'data: {"type":"message_stop"}\n\n'
    )


class HeldText:
    def __init__(self, text):
        self.body = text_turn(text)
        self.release = threading.Event()

    def chunks(self):
        end = self.body.index(b'data: {"type":"content_block_stop"')
        yield self.body[:end]
        self.release.wait()
        yield self.body[end:]


def text_turn(text, stop_reason="end_turn"):
    """One text block, ended with `stop_reason` (e.g. "max_tokens" to make the loop ask to continue)."""
    return (
        b'data: {"type":"message_start","message":{"id":"m3","role":"assistant","model":"x","usage":{"input_tokens":1,"output_tokens":1}}}\n\n'
        b'data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\n'
        + ('data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":%s}}\n\n' % _json_str(text)).encode()
        + b'data: {"type":"content_block_stop","index":0}\n\n'
        + ('data: {"type":"message_delta","delta":{"stop_reason":"%s"},"usage":{"output_tokens":1}}\n\n' % stop_reason).encode()
        + b'data: {"type":"message_stop"}\n\n'
    )


def text_then_tool(text, tool, tool_input):
    """A text block, then one tool call (`tool_input` is the JSON input string), ending with tool_use."""
    return (
        b'data: {"type":"message_start","message":{"id":"m4","role":"assistant","model":"x","usage":{"input_tokens":1,"output_tokens":1}}}\n\n'
        b'data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\n'
        + ('data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":%s}}\n\n' % _json_str(text)).encode()
        + b'data: {"type":"content_block_stop","index":0}\n\n'
        + ('data: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"t1","name":"%s","input":{}}}\n\n' % tool).encode()
        + ('data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":%s}}\n\n' % _json_str(tool_input)).encode()
        + b'data: {"type":"content_block_stop","index":1}\n\n'
        b'data: {"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":5}}\n\n'
        b'data: {"type":"message_stop"}\n\n'
    )


def _json_str(s):
    import json
    return json.dumps(s)


class _LoopbackHTTPServer(http.server.ThreadingHTTPServer):
    allow_reuse_address = True

    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        host, port = self.server_address[:2]
        self.server_name = str(host)
        self.server_port = int(port)


class SlowModels(http.server.BaseHTTPRequestHandler):
    """`/v1/models` that answers after DELAY_S. With the probe on and no cached
    copy, App.init waits for it: a startup that is visibly slow."""

    DELAY_S = 2.5
    answered = []

    @classmethod
    def serve(cls, delay_s):
        cls.DELAY_S = delay_s
        cls.answered = []
        server = _LoopbackHTTPServer(("127.0.0.1", 0), cls)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        return server, f"http://127.0.0.1:{server.server_port}/v1/messages"

    def log_message(self, *args):  # noqa: D401
        return

    def do_GET(self):  # noqa: N802
        if self.path != "/v1/models":
            self.send_error(404)
            return
        time.sleep(self.DELAY_S)
        body = b'{"data":[{"id":"claude-sonnet-4-5","max_tokens":8192,"max_input_tokens":200000}]}'
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body)))
        self.send_header("connection", "close")
        self.end_headers()
        self.wfile.write(body)
        SlowModels.answered.append(time.monotonic())


class SlowMockServer:
    """逐连接回放 turns[i]。turn bytes 里的 `__DELAY__<sec>\\n` 标记被解释成 sleep(用于宽窗口)。"""

    def __init__(self, turns):
        self.turns = turns
        self.turn_idx = 0
        self.requests = []
        self._srv = None
        self._thr = None
        self.port = None

    def __enter__(self):
        outer = self

        class H(http.server.BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def do_POST(self):
                ln = int(self.headers.get('content-length', 0))
                outer.requests.append(self.rfile.read(ln))
                idx = min(outer.turn_idx, len(outer.turns) - 1)
                outer.turn_idx += 1
                body = outer.turns[idx]
                if isinstance(body, HttpError):
                    self.send_response(body.status)
                    self.send_header('content-type', 'application/json')
                    self.send_header('content-length', str(len(body.body)))
                    self.end_headers()
                    self.wfile.write(body.body)
                    return
                self.send_response(200)
                self.send_header('content-type', 'text/event-stream')
                self.end_headers()
                # 逐段写,遇 __DELAY__ 标记 sleep。
                chunks = body.chunks() if isinstance(body, HeldText) else _split_delays(body)
                for chunk in chunks:
                    if isinstance(chunk, float):
                        time.sleep(chunk)
                    else:
                        try:
                            self.wfile.write(chunk)
                            self.wfile.flush()
                        except (BrokenPipeError, ConnectionResetError):
                            return

        socketserver.TCPServer.allow_reuse_address = True
        self._srv = socketserver.TCPServer(("127.0.0.1", 0), H)
        self.port = self._srv.server_address[1]
        self._thr = threading.Thread(target=self._srv.serve_forever, daemon=True)
        self._thr.start()
        return self

    @property
    def url(self):
        return "http://127.0.0.1:%d/v1/messages" % self.port

    def __exit__(self, *a):
        for turn in self.turns:
            if isinstance(turn, HeldText):
                turn.release.set()
        if self._srv:
            self._srv.shutdown()
            self._srv.server_close()
            self._thr.join()


def _split_delays(body):
    """把 bytes 按 `__DELAY__<sec>\\n` 标记切成 [bytes, float(sleep), bytes, ...]。"""
    out = []
    i = 0
    marker = b'__DELAY__'
    while i < len(body):
        j = body.find(marker, i)
        if j == -1:
            out.append(body[i:])
            break
        if j > i:
            out.append(body[i:j])
        nl = body.find(b'\n', j)
        sec = float(body[j + len(marker):nl])
        out.append(sec)
        i = nl + 1
    return out
