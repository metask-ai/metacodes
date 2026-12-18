'use strict';

const readline = require('node:readline');

function send(message) {
  process.stdout.write(`${JSON.stringify({ jsonrpc: '2.0', ...message })}\n`);
}

readline.createInterface({ input: process.stdin }).on('line', (line) => {
  let request;
  try {
    request = JSON.parse(line);
  } catch {
    return;
  }
  if (request.id === undefined) return;
  const { id, method, params } = request;
  if (method === 'initialize') {
    send({ id, result: { protocolVersion: '2024-11-05', capabilities: { tools: {} }, serverInfo: { name: 'mock-mcp-node', version: '1' } } });
  } else if (method === 'tools/list') {
    send({ id, result: { tools: [{ name: 'echo', description: 'echoes its message', inputSchema: { type: 'object', properties: { message: { type: 'string' } } } }] } });
  } else if (method === 'tools/call') {
    const message = params && params.arguments && params.arguments.message;
    send({ id, result: { content: [{ type: 'text', text: message || 'done' }] } });
  } else if (method === 'server/discover') {
    send({ id, error: { code: -32601, message: 'Method not found' } });
  } else {
    send({ id, result: {} });
  }
});
