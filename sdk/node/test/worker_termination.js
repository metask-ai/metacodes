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

async function runWorker({ scenario, workspace, baseUrl }) {
  const { Runtime, tool } = require('..');
  function waiting() {
    parentPort.postMessage(scenario);
    return new Promise(() => {});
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

function threadCount() {
  if (process.platform === 'linux') return fs.readdirSync('/proc/self/task').length;
  if (process.platform === 'win32') {
    return Number(execFileSync('powershell.exe', ['-NoProfile', '-Command', `(Get-Process -Id ${process.pid}).Threads.Count`]));
  }
  return execFileSync('ps', ['-M', '-p', String(process.pid)], { encoding: 'utf8' }).trim().split('\n').length - 1;
}

function worker(scenario, workspace, baseUrl) {
  return new Worker(__filename, { workerData: { scenario, workspace, baseUrl } });
}

async function terminate(scenario, workspace) {
  const target = worker(scenario, workspace);
  assert.deepEqual(await once(target, 'message'), [scenario]);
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

async function runChild(scenario, workspace) {
  if (scenario === 'model') {
    await terminate(scenario, workspace);
    await delay(2000);
  } else if (scenario === 'late') await lateResponse(workspace);
  else await callbacks(workspace);
  console.log('process survived');
}

if (isMainThread) runChild(process.argv[2], process.argv[3]);
else runWorker(workerData);
