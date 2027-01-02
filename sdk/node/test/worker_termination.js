'use strict';

const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const { once } = require('node:events');
const fs = require('node:fs');
const path = require('node:path');
const { setTimeout: delay } = require('node:timers/promises');
const { isMainThread, parentPort, workerData, Worker } = require('node:worker_threads');
const { startMockProvider } = require('./mock_provider');
const { mcpFixture } = require('./mock_mcp');

function options(workspace, baseUrl) {
  return { workspace, workspaceHome: workspace, baseUrl, apiKey: 'test-key', permissionMode: 'full_access' };
}

async function runWorker({ scenario, workspace, baseUrl, phase, sab }) {
  const { Runtime, tool } = require('..');
  function waiting() {
    parentPort.postMessage(scenario);
    return new Promise(() => {});
  }
  if (scenario === 'cold_load_worker') {
    const gate = new Int32Array(sab);
    Atomics.add(gate, 0, 1);
    while (Atomics.load(gate, 1) === 0) Atomics.wait(gate, 1, 0, 50);
    const runtime = new Runtime({ tools: [] });
    const session = runtime.session('mock-model', options(workspace, baseUrl));
    const res = await session.run('ping');
    assert.equal(res.stopReason, 'end_turn');
    runtime.close();
    parentPort.postMessage({ ok: true });
    return;
  }
  if (scenario === 'rollback_worker') {
    const okPeer = mcpFixture('ok', 1);
    const badIdentity = { ...mcpFixture('bad1', 2).server, serverBindingIdentity: new Uint8Array(31) };
    const badCore = { ...mcpFixture('bad2', 3).server, timeoutMs: 0 };
    assert.throws(() => new Runtime({ tools: [], mcpServers: [okPeer.server, badIdentity] }), TypeError);
    assert.throws(() => new Runtime({ tools: [], mcpServers: [okPeer.server, badCore] }), { code: 'INVALID_ARGUMENT' });
    await new Promise((resolve) => setImmediate(resolve));
    const hold = tool({ name: 'hold', handler: waiting });
    const provider = await startMockProvider([['tool', 'hold', {}]]);
    const runtime = new Runtime({ tools: [], hostTools: [hold] });
    await runtime.session('mock-model', options(workspace, provider.baseUrl)).run('hi');
    return;
  }
  if (scenario === 'stream_write_worker') {
    const chunk = Buffer.alloc(1024, 0x61);
    const stream = {
      name: 'hold',
      handler(args, { sink }) {
        assert.equal(sink.write(chunk), 'ok');
        parentPort.postMessage('stream_write_worker');
        while (sink.write(chunk) === 'ok') {}
        return { status: 'failed', detail: 'closed' };
      },
    };
    const provider = await startMockProvider([['tool', 'hold', {}]]);
    const runtime = new Runtime({ tools: [], hostStreamTools: [stream] });
    await runtime.session('mock-model', options(workspace, provider.baseUrl)).run('hi');
    return;
  }
  if (scenario === 'dynamic_mcp_worker') {
    const runtime = new Runtime({ tools: [] });
    const session = runtime.session('mock-model', options(workspace, baseUrl));
    const dummies = [];
    if (phase === 'fast') {
      const middleRuntime = new Runtime({ tools: [] });
      for (let i = 0; i < 16; i++) dummies.push(middleRuntime.session('mock-model', options(workspace, baseUrl)));
    } else {
      const middleProvider = await startMockProvider([
        ['tool', 'Bash', { command: 'sleep 30', run_in_background: true }],
        ['text', 'bg-started'],
      ]);
      const middleRuntime = new Runtime({ tools: ['Bash'] });
      const middleSession = middleRuntime.session('mock-model', {
        ...options(workspace, middleProvider.baseUrl),
        shell: 'unrestricted',
      });
      await middleSession.run('start-bg');
      dummies.push(middleSession);
    }
    const peer = mcpFixture('dyn', 1, {
      requestToolStream() {
        setImmediate(() => parentPort.postMessage('entered'));
        return new Promise(() => {});
      },
    });
    peer.server.timeoutMs = 60_000;
    await runtime.applyMcpConfiguration({ desiredRevision: 1n, servers: [peer.server] });
    session.updateMcpSelection(peer.select('echo'));
    const toolName = session.describe().mcp.tools[0].model_name;
    parentPort.postMessage({ toolName, dummyCount: dummies.length });
    const gate = new Int32Array(sab);
    while (Atomics.load(gate, 0) === 0) Atomics.wait(gate, 0, 0, 50);
    await session.run('use-dynamic-mcp');
    return;
  }
  if (scenario === 'compact_early_worker') {
    const runtime = new Runtime({ tools: [] });
    const durableBudget = {
      hardBytes: 240n << 20n, softBytes: 200n << 20n, inputCapBytes: 16n << 20n,
      providerRequestCapBytes: 200n << 20n, providerResultCapBytes: 4n << 20n,
      toolResultCapBytes: 2n << 20n, mcpResultCapBytes: 2n << 20n,
      auditReserveBytes: 4096n, terminalReserveBytes: 1024n,
    };
    const session = runtime.session('mock-model', {
      ...options(workspace, baseUrl),
      durableBudget,
    });
    if (phase === 'fast') {
      session.appendInput(`history-0 ${'A'.repeat(600 * 1024)}`);
    } else {
      const bigBlock = 'A'.repeat(10 * 1024 * 1024);
      for (let i = 0; i < 8; i++) session.appendInput(`history-${i} ${bigBlock}`);
    }
    for (let i = 0; i < 11; i++) session.appendInput(`recent-${i}`);
    const waitArr = new Int32Array(new SharedArrayBuffer(4));
    const pending = session.compact();
    pending.catch(() => {});
    parentPort.postMessage('compact_started');
    Atomics.wait(waitArr, 0, 0);
    return;
  }
  if (scenario === 'escape_worker') {
    const syncPause = () => {
      parentPort.postMessage('entered');
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0);
    };
    const config = { tools: [] };
    const sessionOptions = { ...options(workspace, baseUrl), persistTranscript: true };
    if (phase === 'host') config.hostTools = [tool({ name: 'hold', handler: syncPause })];
    if (phase === 'stream') config.hostStreamTools = [{ name: 'hold', handler: syncPause }];
    if (phase === 'requestToolStream') {
      const peer = mcpFixture('local', 1, { requestToolStream: syncPause });
      peer.server.timeoutMs = 60_000;
      config.mcpServers = [peer.server];
      sessionOptions.mcpSelection = peer.select('echo');
    }
    const runtime = new Runtime(config);
    if (config.mcpServers) await runtime.refreshMcp();
    const session = runtime.session('mock-model', sessionOptions);
    const trailingRuntime = new Runtime({ tools: [] });
    const trailing = [];
    for (let k = 0; k < 48; k++) trailing.push(trailingRuntime.session('mock-model', options(workspace, baseUrl)));
    const toolName = config.mcpServers ? session.describe().mcp.tools[0].model_name : 'hold';
    parentPort.postMessage({ toolName, trailingCount: trailing.length });
    if (sab) {
      const gate = new Int32Array(sab);
      while (Atomics.load(gate, 0) === 0) Atomics.wait(gate, 0, 0, 50);
    }
    if (phase === 'admission') session._runThreadHook = (stage) => { if (stage === 2) syncPause(); };
    await session.run(`run-${phase}`);
    return;
  }
  if (scenario === 'model') {
    const provider = await startMockProvider([['hold', waiting]]);
    await new Runtime({ tools: [] }).session('mock-model', options(workspace, provider.baseUrl)).run('hi');
    return;
  }
  if (scenario === 'survivor') {
    const runtime = new Runtime({ tools: [] });
    const session = runtime.session('mock-model', options(workspace, baseUrl));
    parentPort.postMessage('ready');
    await once(parentPort, 'message');
    parentPort.postMessage((await session.run('hi')).text);
    runtime.close();
    return;
  }
  const config = { tools: [] };
  const sessionOptions = options(workspace, baseUrl);
  const step = ['tool', 'hold', {}];
  const hold = tool({ name: 'hold', handler: waiting });
  if (scenario === 'host') config.hostTools = [hold];
  if (scenario === 'stream') config.hostStreamTools = [hold];
  if (scenario === 'ui') {
    config.hostTools = [tool({ name: 'hold', handler: assert.fail })];
    delete sessionOptions.permissionMode;
    sessionOptions.onUiRequest = waiting;
  }
  if (scenario === 'late') config.tools = ['Write'];
  if (scenario === 'pending') {
    config.tools = ['Bash'];
    sessionOptions.shell = 'unrestricted';
    sessionOptions.hasPendingInput = pause;
    step[1] = 'Bash';
    step[2] = { command: 'sleep 30', run_in_background: true };
  }
  if (['open', 'request', 'notify', 'requestToolStream'].includes(scenario)) {
    const peer = mcpFixture('local', 1, { [scenario]: waiting });
    peer.server.timeoutMs = 60_000;
    config.mcpServers = [peer.server];
    sessionOptions.mcpSelection = peer.select('echo');
  }
  const runtime = new Runtime(config);
  if (config.mcpServers) await runtime.refreshMcp();
  if (!baseUrl) sessionOptions.baseUrl = (await startMockProvider([step])).baseUrl;
  const session = runtime.session('mock-model', sessionOptions);
  if (scenario === 'pending') session.setRunPolicy({ background_job_notifications: true });
  if (config.mcpServers) step[1] = session.describe().mcp.tools[0].model_name;
  function pause() {
    waiting();
    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0);
  }
  if (scenario === 'admission') session._runThreadHook = (stage) => { if (stage === 2) pause(); };
  await session.run('hi', scenario === 'gate' ? { requestGate: pause } : {});
  assert.fail(`${scenario} returned before termination`);
}

const WIN32_THREAD_COUNT_PY = [
  'import ctypes, sys',
  'from ctypes import wintypes',
  'TH32CS_SNAPTHREAD = 0x00000004',
  'INVALID_HANDLE_VALUE = ctypes.c_void_p(-1).value',
  'class THREADENTRY32(ctypes.Structure):',
  '    _fields_ = [',
  "        ('dwSize', wintypes.DWORD),",
  "        ('cntUsage', wintypes.DWORD),",
  "        ('th32ThreadID', wintypes.DWORD),",
  "        ('th32OwnerProcessID', wintypes.DWORD),",
  "        ('tpBasePri', wintypes.LONG),",
  "        ('tpDeltaPri', wintypes.LONG),",
  "        ('dwFlags', wintypes.DWORD),",
  '    ]',
  "kernel32 = ctypes.WinDLL('kernel32', use_last_error=True)",
  'CreateToolhelp32Snapshot = kernel32.CreateToolhelp32Snapshot',
  'CreateToolhelp32Snapshot.argtypes = [wintypes.DWORD, wintypes.DWORD]',
  'CreateToolhelp32Snapshot.restype = wintypes.HANDLE',
  'Thread32First = kernel32.Thread32First',
  'Thread32First.argtypes = [wintypes.HANDLE, ctypes.POINTER(THREADENTRY32)]',
  'Thread32First.restype = wintypes.BOOL',
  'Thread32Next = kernel32.Thread32Next',
  'Thread32Next.argtypes = [wintypes.HANDLE, ctypes.POINTER(THREADENTRY32)]',
  'Thread32Next.restype = wintypes.BOOL',
  'CloseHandle = kernel32.CloseHandle',
  'CloseHandle.argtypes = [wintypes.HANDLE]',
  'CloseHandle.restype = wintypes.BOOL',
  'pid = int(sys.argv[1])',
  'snap = CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0)',
  'if snap is None or snap == INVALID_HANDLE_VALUE:',
  '    sys.exit(1)',
  'try:',
  '    entry = THREADENTRY32()',
  '    entry.dwSize = ctypes.sizeof(THREADENTRY32)',
  '    if not Thread32First(snap, ctypes.byref(entry)):',
  '        sys.exit(1)',
  '    count = 0',
  '    while True:',
  '        if entry.th32OwnerProcessID == pid:',
  '            count += 1',
  '        entry.dwSize = ctypes.sizeof(THREADENTRY32)',
  '        ctypes.set_last_error(0)',
  '        if not Thread32Next(snap, ctypes.byref(entry)):',
  '            if ctypes.get_last_error() not in (0, 18):',
  '                sys.exit(1)',
  '            break',
  '    if count <= 0:',
  '        sys.exit(1)',
  '    print(count)',
  'finally:',
  '    CloseHandle(snap)',
].join('\n');

function win32ThreadCount() {
  try {
    const out = execFileSync(
      'python',
      ['-I', '-B', '-c', WIN32_THREAD_COUNT_PY, String(process.pid)],
      { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], timeout: 10_000 },
    ).trim();
    if (/^[1-9]\d*$/.test(out)) return Number(out);
    throw new Error(`invalid python thread count: ${JSON.stringify(out)}`);
  } catch (error) {
    if (error && (error.code === 'ENOENT' || error.code === 'EACCES' || error.status === 9009)) {
      return Number(
        execFileSync(
          'powershell.exe',
          ['-NoProfile', '-Command', `(Get-Process -Id ${process.pid}).Threads.Count`],
          { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] },
        ).trim(),
      );
    }
    throw error;
  }
}

function threadCount() {
  if (process.platform === 'linux') return fs.readdirSync('/proc/self/task').length;
  if (process.platform === 'win32') return win32ThreadCount();
  return execFileSync('ps', ['-M', '-p', String(process.pid)], { encoding: 'utf8' }).trim().split('\n').length - 1;
}

function worker(scenario, workspace, baseUrl, extra = {}) {
  return new Worker(__filename, { workerData: { scenario, workspace, baseUrl, ...extra } });
}

async function waitMessage(target) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(new Error('timed out waiting for Worker message')), 10_000);
  try {
    const outcome = await Promise.race([
      once(target, 'message', { signal: controller.signal }).then(([value]) => ({ kind: 'message', value })),
      once(target, 'exit', { signal: controller.signal }).then(([code]) => ({ kind: 'exit', code })),
    ]);
    if (outcome.kind === 'exit') throw new Error(`Worker exited before posting message (code ${outcome.code})`);
    return outcome.value;
  } finally {
    clearTimeout(timer);
    controller.abort();
  }
}

async function terminate(scenario, workspace) {
  const target = worker(scenario, workspace);
  assert.deepEqual(await waitMessage(target), scenario);
  await target.terminate();
}

async function lateResponse(workspace) {
  const file = path.join(workspace, 'late.txt');
  let started, answer;
  const requested = new Promise((resolve) => { started = resolve; });
  const response = new Promise((resolve) => { answer = resolve; });
  const provider = await startMockProvider([() => { started(); return response; }]);
  const target = worker('late', workspace, provider.baseUrl);
  target.on('error', (error) => { throw error; });
  await requested;
  await target.terminate();
  answer(['tool', 'Write', { file_path: file, content: 'unexpected' }]);
  await delay(500);
  assert.equal(provider.requests.length, 1);
  assert.equal(fs.existsSync(file), false);
  await provider.close();
}

async function callbacks(workspace) {
  const { Runtime } = require('..');
  const provider = await startMockProvider([['text', 'warm'], ['text', 'main'], ['text', 'peer']]);
  const runtime = new Runtime({ tools: [] });
  const main = runtime.session('mock-model', options(workspace, provider.baseUrl));
  assert.equal((await main.run('hi')).text, 'warm');
  const peer = worker('survivor', workspace, provider.baseUrl);
  assert.deepEqual(await once(peer, 'message'), ['ready']);
  const before = threadCount();
  for (let i = 0; i < 3; i++) {
    for (const scenario of ['host', 'stream', 'ui', 'open', 'request', 'notify', 'requestToolStream', 'gate', 'pending', 'admission']) {
      await terminate(scenario, workspace);
    }
  }
  await delay(200);
  const after = threadCount();
  assert.ok(after <= before + 1, `threads grew from ${before} to ${after}`);
  assert.equal((await main.run('hi')).text, 'main');
  const exited = once(peer, 'exit');
  peer.postMessage('go');
  assert.deepEqual(await once(peer, 'message'), ['peer']);
  assert.deepEqual(await exited, [0]);
  runtime.close();
  await provider.close();
}

async function syncEscape(phase, workspace) {
  const { Runtime } = require('..');
  const checkRuntime = new Runtime({ tools: [] });
  const subWorkspace = fs.mkdtempSync(path.join(workspace, `${phase}-`));
  let stepTool = 'hold';
  const sab = new SharedArrayBuffer(4);
  const gate = new Int32Array(sab);
  const provider = await startMockProvider(
    phase === 'admission'
      ? [['text', 'escaped-admission']]
      : [() => ['tool', stepTool, {}], ['text', 'escaped-turn-2']],
  );
  try {
    const target = worker('escape_worker', subWorkspace, provider.baseUrl, { phase, sab });
    const info = await waitMessage(target);
    stepTool = info.toolName;
    Atomics.store(gate, 0, 1);
    Atomics.notify(gate, 0, 1);
    assert.equal(await waitMessage(target), 'entered');
    assert.equal(provider.requests.length, phase === 'admission' ? 0 : 1);
    await target.terminate();
    await delay(50);
    if (phase === 'admission') {
      assert.equal(provider.requests.length, 0, 'terminated admission Worker sent a provider request');
      assert.equal(checkRuntime.listSessions({ cwd: subWorkspace }).sessions.length, 0, 'terminated admission Worker entered run_input');
    } else {
      assert.equal(provider.requests.length, 1, `terminated ${phase} Worker escaped into Turn 2 provider request`);
    }
  } finally {
    checkRuntime.close();
    await provider.close();
  }
}

async function dynamicMcpEscape(workspace) {
  const subWorkspace = fs.mkdtempSync(path.join(workspace, 'dyn-mcp-'));
  let stepTool = 'hold';
  const sab = new SharedArrayBuffer(4);
  const gate = new Int32Array(sab);
  const provider = await startMockProvider([
    () => ['tool', stepTool, {}],
    ['text', 'escaped-dynamic-mcp-turn-2'],
  ]);
  try {
    const target = worker('dynamic_mcp_worker', subWorkspace, provider.baseUrl, { sab });
    const info = await waitMessage(target);
    stepTool = info.toolName;
    Atomics.store(gate, 0, 1);
    Atomics.notify(gate, 0, 1);
    assert.equal(await waitMessage(target), 'entered');
    assert.equal(provider.requests.length, 1);
    await target.terminate();
    await delay(50);
    assert.equal(provider.requests.length, 1, 'terminated dynamic-MCP Worker escaped into Turn 2 provider request');
  } finally {
    await provider.close();
  }
}

async function compactEarly(phase, workspace) {
  const { performance } = require('node:perf_hooks');
  const subWorkspace = fs.mkdtempSync(path.join(workspace, `compact-${phase}-`));
  let summaryRequests = 0;
  const provider = await startMockProvider([
    async () => {
      summaryRequests += 1;
      await delay(2500);
      return ['text', '<summary>done</summary>'];
    },
  ]);
  try {
    const target = worker('compact_early_worker', subWorkspace, provider.baseUrl, { phase });
    assert.equal(await waitMessage(target), 'compact_started');
    const t0 = performance.now();
    await target.terminate();
    const elapsed = performance.now() - t0;
    await delay(50);
    assert.equal(summaryRequests, 0, `terminated compact (${phase}) still sent summary request (elapsed=${elapsed.toFixed(1)}ms)`);
    assert.ok(elapsed < 1800, `terminated compact (${phase}) stalled for ${elapsed.toFixed(1)}ms waiting on uncancelled summary request`);
  } finally {
    await provider.close();
  }
}

async function coldLoad(workspace) {
  const count = 6;
  const provider = await startMockProvider(Array.from({ length: count }, (_, i) => ['text', `ok-${i}`]));
  try {
    const sab = new SharedArrayBuffer(8);
    const gate = new Int32Array(sab);
    const workers = Array.from({ length: count }, () => worker('cold_load_worker', workspace, provider.baseUrl, { sab }));
    const resultsPromise = Promise.all(workers.map((target) => waitMessage(target)));
    resultsPromise.catch(() => {});
    while (Atomics.load(gate, 0) < count) {
      await Promise.race([delay(2), resultsPromise]);
    }
    Atomics.store(gate, 1, 1);
    Atomics.notify(gate, 1, count);
    const results = await resultsPromise;
    for (const res of results) assert.equal(res.ok, true);
    await Promise.all(workers.map((target) => target.terminate()));
  } finally {
    await provider.close();
  }
}

async function runChild(scenario, workspace) {
  if (scenario === 'model') {
    await terminate(scenario, workspace);
    await delay(2000);
  } else if (scenario === 'late') await lateResponse(workspace);
  else if (scenario === 'rollback') await terminate('rollback_worker', workspace);
  else if (scenario === 'stream_write') await terminate('stream_write_worker', workspace);
  else if (scenario === 'cold_load') await coldLoad(workspace);
  else if (scenario === 'dynamic_mcp') await dynamicMcpEscape(workspace);
  else if (scenario && scenario.startsWith('compact_early:')) await compactEarly(scenario.slice('compact_early:'.length), workspace);
  else if (scenario && scenario.startsWith('escape:')) await syncEscape(scenario.slice('escape:'.length), workspace);
  else await callbacks(workspace);
  console.log('process survived');
}

if (isMainThread) {
  runChild(process.argv[2], process.argv[3]).catch((error) => {
    console.error(error);
    process.exit(1);
  });
} else {
  runWorker(workerData).catch((error) => {
    console.error(error);
    process.exit(1);
  });
}
