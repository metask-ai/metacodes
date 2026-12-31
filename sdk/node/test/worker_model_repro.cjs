const { Worker, isMainThread, parentPort } = require('node:worker_threads');
const { mkdtempSync } = require('node:fs');
const { join } = require('node:path');
const { tmpdir } = require('node:os');

if (isMainThread) {
  const worker = new Worker(__filename);
  worker.once('message', async () => {
    await worker.terminate();
    setTimeout(() => console.log('进程还在'), 2000);
  });
} else (async () => {
  const { Runtime } = require(join(process.cwd(), 'index.js'));
  const { startMockProvider } = require(join(process.cwd(), 'test', 'mock_provider.js'));
  const provider = await startMockProvider([['hold', () => parentPort.postMessage('waiting')]]);
  const session = new Runtime({ tools: [] }).session('mock-model', {
    baseUrl: provider.baseUrl, apiKey: 'test-key', workspace: mkdtempSync(join(tmpdir(), 'worker-')),
  });
  await session.run('hi');
})();
