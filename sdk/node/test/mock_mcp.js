'use strict';

function mcpFixture(namespace = 'local', binding = 1, overrides = {}) {
  const opened = [], closed = [], notified = [], calls = [];
  let onClose;
  const firstClose = new Promise((resolve) => { onClose = resolve; });
  const connector = {
    async open(options) {
      const connection = { ...options };
      opened.push(connection);
      return { status: 'ok', connection };
    },
    async request({ requestJson, connection }) {
      const { id, method } = JSON.parse(requestJson);
      const tools = ['echo', 'other'].map((name) => ({ name, inputSchema: { type: 'object' } }));
      const result = method === 'initialize'
        ? { protocolVersion: connection.requestedEra, capabilities: { tools: {} }, serverInfo: { name: namespace, version: '1' } }
        : { tools };
      const body = Buffer.from(JSON.stringify({ jsonrpc: '2.0', id, result }));
      return { status: 'response', httpStatus: server.transport === 'stdio' ? 0 : 200, body };
    },
    async notify({ connection, notificationJson }) {
      notified.push([connection, JSON.parse(notificationJson).method]);
      return 'ok';
    },
    async requestToolStream({ connection, requestJson, sink }) {
      const { id, method, params } = JSON.parse(requestJson);
      calls.push({ connection, method, params, sink });
      const result = { content: [{ type: 'text', text: namespace + '/' + params.name }] };
      const frame = Buffer.from(JSON.stringify({ jsonrpc: '2.0', id, result }));
      if (sink.write(frame.subarray(0, 1)) !== 'ok') return 'fatal';
      await new Promise((resolve) => setImmediate(resolve));
      return sink.write(frame.subarray(1)) === 'ok' ? 'response' : 'fatal';
    },
    async close(connection) { closed.push(connection); onClose(connection); },
    ...overrides,
  };
  const server = {
    namespace, serverBindingIdentity: new Uint8Array(32).fill(binding),
    configurationFingerprint: new Uint8Array(32).fill(binding + 1),
    clientName: 'test', clientVersion: '1', timeoutMs: 5000,
    transport: 'stdio', negotiationPolicy: 'legacy_only', connector,
  };
  const select = (...names) => ({ selectors: names.map((toolName) => ({ toolName, serverBindingIdentity: server.serverBindingIdentity })) });
  return { server, select, opened, closed, firstClose, notified, calls };
}

module.exports = { mcpFixture };
