'use strict';
// Embed the metacodes agent runtime (AgentCore C ABI) in Node.js.
// See README.md; the native bridge is src/addon.c.

const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { isUint8Array } = require('node:util/types');
const { isMainThread } = require('node:worker_threads');

const ABI_REVISION = 40;
const AUTO_TITLE_DEFAULT = 0;
const AUTO_TITLE_ON = 1;
const AUTO_TITLE_OFF = 2;
const SYNC_GATE_OFF = 0;
const SYNC_GATE_ON = 1;
const BUILTIN_TOOLS = [
  'ExecuteCode',
  'Read', 'Write', 'Edit', 'Glob', 'Grep', 'Bash', 'BashOutput', 'KillShell',
  'ReadArtifact', 'ApplyPatch', 'NotebookEdit', 'Monitor', 'PushNotification', 'CodeMap', 'FindSymbol',
  'KgRemember', 'KgRecall', 'KgContext', 'FormalAuditTask',
  'CronCreate', 'CronDelete', 'CronList', 'ScheduleWakeup',
  'WebSearch', 'WebFetch', 'AskUserQuestion',
  'ListMcpResourcesTool', 'ReadMcpResourceTool',
  'EnterWorktree', 'ExitWorktree',
  'ToolSearch', 'CallTool',
  'Agent', 'Task', 'TaskBatch',
  'TaskCreate', 'TaskUpdate', 'TaskList', 'TaskGet', 'TaskStop', 'TaskOutput',
];
const DEFAULT_TOOLS = ['Read'];
const SHELL_TOOLS = ['Bash', 'BashOutput', 'KillShell', 'Monitor'];
// The CLI agent loop's own default (packages/coding/src/core/agent_loop.zig Options.max_turns).
const DEFAULT_MAX_TURNS = 400;
const MAX_TURNS = 1000;
// Revision 28: RunOptionsV1.stream_retry_budget runs from 0 to this.
const MAX_STREAM_RETRY_BUDGET = 8;
const PROVIDERS = { anthropic: 1, openai: 2, gemini: 3, bedrock: 4 };
const PERMISSION_MODE_NAMES = { 1: 'default', 2: 'acceptEdits', 3: 'auto', 4: 'dontAsk', 5: 'bypassPermissions' };
const PERMISSION_MODES = {
  default: 1, acceptEdits: 2, auto: 3, dontAsk: 4, bypassPermissions: 5,
  accept_edits: 2, dont_ask: 4, bypass_permissions: 5, prompt: 1, bypass: 5, full_access: 5,
};

function permissionModeCode(name) {
  if (typeof name !== 'string' || name.length > 32) return null;
  const exact = Object.hasOwn(PERMISSION_MODES, name) ? PERMISSION_MODES[name] : null;
  if (exact !== null) return exact;
  const snake = name.replaceAll('-', '_');
  return Object.hasOwn(PERMISSION_MODES, snake) ? PERMISSION_MODES[snake] : null;
}
const LOG_LEVELS = { from_environment: 0, debug: 1, info: 2, warn: 3, error: 4 };
const LOG_STDERR = { allowed: 0, suppressed: 1 };
const INSTALL_LAYOUTS = { development: 0, release: 1 };
const SIGNAL_POLICIES = { default: 0, sigpipe_ignored: 1 };
const TELEMETRY = { off: 0, on: 1 };
const PLUGIN_LAYERS = { builtin: 1, personal: 2, project: 3, session: 4, managed: 5 };
const TEAM_ROLES = { lead: 1, member: 2 };
const PROMPT_OPS = { add: 1, replace: 2, remove: 3 };
const SHELL_POLICIES = { disabled: 1, sandboxed: 2, unrestricted: 3 };
const RUN_JOURNAL_MODES = { ephemeral: 0, durable_workspace: 1 };
const TIME_CONTEXTS = { system: 0, utc_offset: 1, off: 2 };
const SKILL_SCOPES = { user: 1, workspace: 2 };
const SKILL_STATES = { on: 0, name_only: 1, user_invocable_only: 2, off: 3 };
const GOAL_ACTIONS = { pause: 1, activate: 2, complete: 3, block: 4 };
const COMPACT_OUTCOMES = { 1: 'compacted', 2: 'no_change', 3: 'degraded', 4: 'aborted' };
const OPENAI_PROTOCOL_RESPONSES = 1;
const RESTORE_OPTIONS = [
  'durableBudget', 'runJournalMode', 'limits', 'skillCatalog', 'skillPolicy', 'mcpSelection', 'team',
  'provider', 'apiKey', 'baseUrl', 'workspace', 'workspaceHome',
  'diagnosticEvents', 'extendedEvents', 'backgroundHostTools', 'hasPendingInput', 'tools', 'permissionMode',
  'shell', 'openaiProtocol', 'allow', 'ask', 'deny', 'modelCapabilities', 'webSearch', 'onEvent', 'onUiRequest',
];
const CAPABILITY_SUPPORTED = 1;
const CAPABILITY_UNSUPPORTED = 2;
const MAX_MODEL_CAPABILITIES = 256;
const STOP_REASONS = {
  1: 'end_turn', 2: 'max_turns', 3: 'aborted', 4: 'tool_error', 5: 'api_error',
  6: 'tool_loop', 7: 'checkpoint_budget_exhausted', 8: 'checkpoint_resource_limit',
  9: 'budget', 10: 'backgrounded',
};
const STOP_ABORTED = 3;
const ABORT_USER_REQUEST = 1;
const ABORT_TIMEOUT = 2;
const CHECKPOINT_OUTCOMES = { 0: 'none', 2: 'budget_exhausted', 3: 'resource_limit' };
const TRANSCRIPT_OUTCOMES = { 0: 'none', 1: 'written', 2: 'failed' };
const TRANSCRIPT_ERRORS = {
  0: null, 1: 'permission_denied', 2: 'no_space', 3: 'path_not_found',
  4: 'path_too_long', 5: 'lock_busy', 6: 'out_of_memory', 7: 'io_error',
  8: 'unsupported_format',
};
const API_KEY_ENV = {
  anthropic: ['ANTHROPIC_API_KEY'],
  openai: ['OPENAI_API_KEY'],
  gemini: ['GEMINI_API_KEY', 'GOOGLE_API_KEY'],
  bedrock: ['AWS_BEARER_TOKEN_BEDROCK'],
};
const RUN_INPUT_TEXT = 1;
const RUN_INPUT_SKILL = 2;
const RUN_INPUT_MULTIMODAL = 3;
const RUN_INPUT_GOAL_CONTINUATION = 4;
const RUN_INPUT_CONTINUE_HISTORY = 5;
const HOST_OK = 0;
const HOST_FAILED = 1;
const HOST_STATUS = { ok: HOST_OK, failed: HOST_FAILED, rejected: 2, fatal: 3 };
const HOST_MEDIA = { text_utf8: 1, json: 2, binary: 3 };
const UI_ANSWERED = 0;
const UI_UNAVAILABLE = 1;
const UI_CANCELLED = 3;
const UI_UNRENDERABLE = 4;
const TOOL_NOT_STARTED = 'the Run was aborted before this tool started';
const TOOL_OUTCOME_UNKNOWN = 'the Run was aborted while this tool was running; its outcome is unknown and its effects may have happened';

const { nativePaths } = require('./location');

function libraryFileName() {
  if (process.platform === 'darwin') return 'libmetask_agentcore.dylib';
  if (process.platform === 'win32') return 'metask_agentcore.dll';
  return 'libmetask_agentcore.so';
}

/** Where the AgentCore shared library is looked for, in order. */
function candidateLibraryPaths(explicit) {
  if (explicit) return [path.resolve(explicit)];
  const name = libraryFileName();
  const paths = [];
  if (process.env.METACODES_AGENTCORE_LIB) paths.push(path.resolve(process.env.METACODES_AGENTCORE_LIB));
  paths.push(path.join(nativePaths().libDir, name));
  if (process.env.METACODES_AGENTCORE_SDK) paths.push(path.join(process.env.METACODES_AGENTCORE_SDK, 'lib', name));
  const opt = path.join(os.homedir(), '.local', 'opt');
  paths.push(path.join(opt, 'metacodes', 'sdk', 'agentcore', 'lib', name));
  paths.push(path.join(opt, 'metacodes-dev', 'sdk', 'agentcore', 'lib', name));
  return paths;
}

let native = null;
let loadedLibrary = null;

function loadNative(explicit) {
  if (!native) {
    const addon = nativePaths().addonPath;
    if (!fs.existsSync(addon)) {
      throw new Error(`metacodes: no native addon for ${process.platform}-${process.arch} at ${addon}`);
    }
    native = require(addon);
  }
  if (loadedLibrary) {
    if (explicit && path.resolve(explicit) !== loadedLibrary) {
      throw new Error(`metacodes: AgentCore is already loaded from ${loadedLibrary}`);
    }
    return native;
  }
  const tried = [];
  for (const candidate of candidateLibraryPaths(explicit)) {
    if (fs.existsSync(candidate)) {
      native.load(candidate);
      loadedLibrary = candidate;
      return native;
    }
    tried.push(candidate);
  }
  const error = new Error(
    'metacodes: AgentCore shared library not found. Set METACODES_AGENTCORE_LIB, or ' +
      'METACODES_AGENTCORE_SDK to an AgentCore bundle. A metacodes install keeps the SDK under ' +
      '<prefix>/sdk/agentcore only when it is installed with one, and an install or update without one ' +
      'removes it: install it again with scripts/install.sh --sdk <AgentCore bundle> (or --dev --with-sdk ' +
      `from a checkout), or install.ps1 -Sdk <AgentCore bundle> on Windows. Tried: ${tried.join(', ')}`,
  );
  error.code = 'LIBRARY_NOT_FOUND';
  throw error;
}

// JSON for a value a handler returned. A value JSON.stringify throws on (a
// BigInt, a cycle) or turns into undefined (a function, a symbol) is the
// handler's error: it must reach the rejection handler that completes the
// pending call, not escape as an unhandled rejection that kills the host or
// leaves AgentCore waiting for a call that never completes.
function copyCapabilities(entries) {
  if (!Array.isArray(entries) || entries.length > MAX_MODEL_CAPABILITIES) {
    throw new RangeError(`modelCapabilities must be an array of at most ${MAX_MODEL_CAPABILITIES} models`);
  }
  return entries.map((entry) => {
    const { model, imageInput, maxInputTokens = 0, maxTokens = 0 } = entry ?? {};
    if (typeof model !== 'string' || model === '') throw new TypeError('model capability needs a non-empty model');
    if (imageInput !== undefined && typeof imageInput !== 'boolean') throw new TypeError('imageInput must be a boolean');
    for (const limit of [maxInputTokens, maxTokens]) {
      if (!Number.isInteger(limit) || limit < 0 || limit > 0xffffffff) {
        throw new RangeError('model token limits must be unsigned 32-bit integers');
      }
    }
    if (imageInput === undefined && !maxInputTokens && !maxTokens) {
      throw new TypeError('model capability requires imageInput or a nonzero token limit');
    }
    const imageCode = imageInput === undefined ? 0 : imageInput ? CAPABILITY_SUPPORTED : CAPABILITY_UNSUPPORTED;
    return { model, imageInput: imageCode, maxInputTokens, maxTokens };
  });
}

function runtimeSettings(settings, runtimeSessionsDir) {
  if (settings === null || typeof settings !== 'object' || Array.isArray(settings)) throw new TypeError('settings must be an object');
  const { stateDir, sessionsDir = runtimeSessionsDir, logLevel, logModules, logFile, logStderr,
    modelPrices, installLayout, signalPolicy, telemetry, kgServiceExecutable, writerProduct, ...rest } = settings;
  const [unknown] = Object.keys(rest);
  if (unknown !== undefined) throw new TypeError(`settings has no field ${unknown}`);
  if (runtimeSessionsDir !== undefined && runtimeSessionsDir !== sessionsDir) throw new TypeError('sessionsDir and settings.sessionsDir differ');
  const strings = { stateDir, sessionsDir, logModules, logFile, kgServiceExecutable, writerProduct };
  for (const [name, value] of Object.entries(strings)) {
    if (value !== undefined && typeof value !== 'string') throw new TypeError(`${name} must be a string`);
  }
  for (const [name, value, codes] of [['logLevel', logLevel, LOG_LEVELS], ['logStderr', logStderr, LOG_STDERR]]) {
    if (value !== undefined && !Object.hasOwn(codes, value)) throw new Error(`${name} must be one of ${Object.keys(codes).join(', ')}`);
  }
  if (!Object.values(strings).some(Boolean) &&
      [logLevel, logStderr, modelPrices, installLayout, signalPolicy, telemetry].every((value) => value === undefined)) return null;
  if (modelPrices !== undefined && !Array.isArray(modelPrices)) throw new TypeError('modelPrices must be an array');
  const resolved = (value) => (value ? path.resolve(value) : '');
  return {
    stateDir: resolved(stateDir),
    sessionsDir: resolved(sessionsDir),
    logModules: logModules ?? '',
    logFile: resolved(logFile),
    logLevelCode: logLevel === undefined ? 0 : LOG_LEVELS[logLevel],
    logStderrCode: logStderr === undefined ? 0 : LOG_STDERR[logStderr],
    modelPrices: Array.from(modelPrices ?? [], (entry) => {
      requireObject('model price', entry);
      const { model, inputPerMtok, outputPerMtok, cacheReadPerMtok, cacheWritePerMtok } = entry;
      return { model: requireString('model', model), inputPerMtok, outputPerMtok, cacheReadPerMtok, cacheWritePerMtok };
    }),
    installLayoutCode: installLayout === undefined ? 0 : enumCode(INSTALL_LAYOUTS, 'installLayout', installLayout),
    signalPolicyCode: signalPolicy === undefined ? 0 : enumCode(SIGNAL_POLICIES, 'signalPolicy', signalPolicy),
    telemetryCode: telemetry === undefined ? 0 : enumCode(TELEMETRY, 'telemetry', telemetry),
    kgServiceExecutable,
    writerProduct,
  };
}

function teamConfig(team) {
  requireObject('team', team);
  const { role, teamName = '', memberName = '', leadSessionId = '', memberLease = '' } = team;
  return {
    roleCode: enumCode(TEAM_ROLES, 'team.role', role),
    teamName: requireString('teamName', teamName),
    memberName: requireString('memberName', memberName),
    leadSessionId: requireString('leadSessionId', leadSessionId),
    memberLease: requireString('memberLease', memberLease),
  };
}

function webSearchBackend(value) {
  if (value === undefined || value === null) return null;
  if (typeof value !== 'object' || Array.isArray(value)) throw new TypeError('webSearch must be an object');
  for (const name of Object.keys(value)) {
    if (!['baseUrl', 'model', 'apiKey', 'authScheme'].includes(name)) throw new TypeError(`webSearch has no option ${name}`);
  }
  const { baseUrl, model, apiKey, authScheme } = value;
  if (typeof baseUrl !== 'string' || baseUrl === '') throw new TypeError('webSearch.baseUrl must be a non-empty string');
  const backend = { base_url: baseUrl };
  for (const [name, field, text] of [['model', 'model', model], ['apiKey', 'api_key', apiKey], ['authScheme', 'auth_scheme', authScheme]]) {
    if (text === undefined) continue;
    if (typeof text !== 'string' || text === '') throw new TypeError(`webSearch.${name} must be a non-empty string`);
    backend[field] = text;
  }
  return backend;
}

function inputParts(input) {
  return Array.from(input, (part) => {
    const { kind, text, mediaType, data } = part ?? {};
    if (kind === 'text' && typeof text === 'string') return { kindCode: 1, text, mediaType: '', data: '' };
    if (kind === 'image' && typeof mediaType === 'string' && typeof data === 'string') return { kindCode: 2, text: '', mediaType, data };
    throw new TypeError("an input part is { kind: 'text', text } or { kind: 'image', mediaType, data }");
  });
}

function copyContextBlocks(blocks) {
  if (!Array.isArray(blocks)) throw new TypeError('contextBlocks must be an array');
  return Array.from(blocks, (block) => {
    const { label, text } = block ?? {};
    if (typeof label !== 'string' || typeof text !== 'string') throw new TypeError('a context block needs a label and a text');
    return { label, text };
  });
}

function copyPromptProfile(profile) {
  if (!Array.isArray(profile)) throw new TypeError('promptProfile must be an array');
  return Array.from(profile, (section) => {
    if (section === null || typeof section !== 'object') throw new TypeError('a promptProfile entry must be an object');
    const { op, id, order = 0, text = '', interpolate = false, ...rest } = section;
    const [unknown] = Object.keys(rest);
    if (unknown !== undefined) throw new TypeError(`a promptProfile entry has no field ${unknown}`);
    if (typeof op !== 'string' || !Object.hasOwn(PROMPT_OPS, op)) throw new TypeError(`promptProfile op must be one of ${Object.keys(PROMPT_OPS).join(', ')}`);
    if (typeof id !== 'string' || typeof text !== 'string') throw new TypeError('promptProfile id and text must be strings');
    if (!Number.isSafeInteger(order)) throw new TypeError('promptProfile order must be a safe integer');
    if (typeof interpolate !== 'boolean') throw new TypeError('promptProfile interpolate must be a boolean');
    return { opCode: PROMPT_OPS[op], id, order, text, interpolate: interpolate ? 1 : 0 };
  });
}

function toJson(value, what) {
  const text = JSON.stringify(value ?? null);
  if (typeof text !== 'string') throw new TypeError(`${what} is not JSON-serializable`);
  return text;
}

// A rejection value can be anything, including one String() throws on
// (Object.create(null)); the text must never throw.
function errorText(error) {
  try {
    return `${error && error.name ? error.name : 'Error'}: ${error && error.message ? error.message : String(error)}`;
  } catch (_) {
    return 'Error: the handler rejected with a value that has no string form';
  }
}

/** Answer a blocked native call exactly once; a second answer would touch freed memory. */
function once(handle, fallbackStatus) {
  let done = false;
  return (status, text, media = 0) => {
    if (done) return;
    done = true;
    native.completeCall(handle, status ?? fallbackStatus, text ?? '', media);
  };
}

function busyError() {
  return Object.assign(new Error('a Run is active on this session'), { code: 'BUSY' });
}

function wasAborted(run) {
  return run !== null && run.abortRequested;
}

function waitingCall(calls, answer, status, text) {
  const controller = new AbortController();
  const call = { answer: () => answer(status, text), end: () => controller.abort() };
  calls.add(call);
  return {
    signal: controller.signal,
    finish: (...result) => {
      calls.delete(call);
      answer(...result);
    },
  };
}

function takeCalls(calls) {
  const taken = [...calls];
  calls.clear();
  return taken;
}

class ToolError extends Error {
  constructor(message, options) {
    super(message, options);
    this.name = 'ToolError';
  }
}

/** Define a tool implemented in JavaScript. `handler(args, context)` may be async; context is { sessionId, runId, jobId, signal }, jobId null unless a background sub-agent made the call, and signal, aborted when the call stops waiting for an answer. */
function tool({ name, description, inputSchema, handler }) {
  if (!name || typeof handler !== 'function') throw new TypeError('tool needs a name and a handler');
  return {
    name,
    description: description || name,
    inputSchema: inputSchema || { type: 'object', properties: {} },
    handler,
  };
}

class UiRequest {
  constructor(kind, data, signal) {
    this.kind = kind;
    this.data = data;
    this.signal = signal;
  }

  get reason() {
    return this.data.reason;
  }

  get toolServer() {
    return this.data.tool ? this.data.tool.server : undefined;
  }

  _permission(choice) {
    if (this.kind !== 'permission') throw new Error('not a permission request');
    const response = {
      permission: choice,
      request_id: this.data.request_id,
      policy_generation: this.data.policy_generation,
    };
    if (choice.endsWith('_session')) {
      if (!this.data.candidate) throw new Error('this request offers no session-scoped answer');
      response.rule_id = this.data.candidate.rule_id;
    }
    return response;
  }

  allowOnce() { return this._permission('allow_once'); }
  allowSession() { return this._permission('allow_session'); }
  denyOnce() { return this._permission('deny_once'); }
  denySession() { return this._permission('deny_session'); }
  allowTool() { return this._permission('allow_tool'); }
  denyTool() { return this._permission('deny_tool'); }

  /** Answer an ask_question request: one array of chosen labels per question. */
  answer(...values) {
    if (this.kind !== 'ask_question') throw new Error('not a question request');
    return { answers: values.map((chosen) => ({ values: [...chosen] })) };
  }
}

/** Rebuilds the final answer from output-segment events (see the ABI document). */
class RunState {
  constructor() {
    this.open = [];
    this.pending = new Map();
    this.finalText = '';
    this.segments = [];
    this.modelError = null;
    this.usage = { input_tokens: 0, output_tokens: 0, cache_read_input_tokens: 0, cache_creation_input_tokens: 0 };
  }

  observe(tag, payload) {
    if (tag === 'output_segment_begin') {
      this.open = [];
    } else if (tag === 'text_chunk') {
      this.open.push(payload);
    } else if (tag === 'output_segment_end') {
      const text = this.open.join('');
      this.open = [];
      const group = payload.group ?? 0;
      this.segments.push({ disposition: payload.disposition, group, text });
      if (payload.disposition === 'continued') {
        if (!this.pending.has(group)) this.pending.set(group, []);
        this.pending.get(group).push(text);
      } else if (payload.disposition === 'final') {
        this.finalText = (this.pending.get(group) || []).join('') + text;
        this.pending.delete(group);
      }
    } else if (tag === 'model_error' && payload && typeof payload === 'object') {
      this.modelError = payload;
    } else if (tag === 'usage' && payload && typeof payload === 'object') {
      for (const key of Object.keys(this.usage)) this.usage[key] += Number(payload[key] || 0);
    }
  }
}

class AgentCoreError extends Error {
  constructor(operation, status, statusName, diagnostic, refusal) {
    super(`${operation} failed: ${statusName}${diagnostic ? `: ${diagnostic}` : ''}`);
    this.name = 'AgentCoreError';
    this.code = statusName;
    this.status = status;
    this.diagnostic = diagnostic || '';
    if (refusal !== undefined) this.refusal = refusal;
    this.candidates = Array.isArray(refusal?.candidates)
      ? refusal.candidates.filter((item) => item && typeof item === 'object' && !Array.isArray(item)).map((item) => ({ ...item }))
      : [];
  }
}

function coreCall(operation, fn, handle, ...args) {
  if (!handle) throw new AgentCoreError(operation, 6, 'INVALID_STATE', 'handle is closed');
  function fail(error) {
    const status = error.status ?? ({ BUSY: 3, INVALID_STATE: 6 })[error.code];
    if (!status) throw error;
    throw new AgentCoreError(operation, status, error.code, error.diagnostic ?? error.message, error.refusal);
  }
  try {
    const result = fn(handle, ...args);
    return result instanceof Promise ? result.catch(fail) : result;
  } catch (error) {
    fail(error);
  }
}

function enumCode(values, name, value) {
  if (typeof value !== 'string') throw new TypeError(`${name} must be a string`);
  if (!Object.hasOwn(values, value)) throw new Error(`${name} must be one of ${Object.keys(values).join(', ')}`);
  return values[value];
}

function uint64(name, value) {
  if (typeof value !== 'bigint') throw new TypeError(`${name} must be a bigint`);
  if (value < 0n || value >= 2n ** 64n) throw new RangeError(`${name} must fit in a uint64`);
  return value;
}

function int32(name, value) {
  if (typeof value !== 'number') throw new TypeError(`${name} must be a number`);
  if (!Number.isInteger(value) || value < -2147483648 || value > 2147483647) {
    throw new RangeError(`${name} must fit in an int32`);
  }
  return value;
}

function requireObject(name, value) {
  if (!value || typeof value !== 'object' || Array.isArray(value)) throw new TypeError(`${name} must be an object`);
}

function requireString(name, value) {
  if (typeof value !== 'string') throw new TypeError(`${name} must be a string`);
  return value;
}

const MCP_TRANSPORTS = { stdio: 1, streamable_http: 2 };
const MCP_POLICIES = { auto: 1, modern_only: 2, legacy_only: 3, legacy_2025_06_only: 4 };
const MCP_PURPOSES = { 1: 'disposable_probe', 2: 'actual' };
const MCP_ERAS = { 1: '2026-07-28', 2: '2025-11-25', 3: '2025-06-18' };
const MCP_ERRORS = { timeout: 1, network_error: 2, auth_error: 3, server_error: 4, child_exit: 5 };
const MCP_OPEN = { ok: 0, ...MCP_ERRORS, fatal: 6 };
const MCP_EXCHANGE = { response: 0, ...MCP_ERRORS, cancelled: 6, indeterminate: 7, fatal: 8 };
const MCP_NOTIFY = { ok: 0, failed: 1 };
const SINK_STATUS = ['ok', 'aborted', 'too_large', 'failed', 'closed'];

function resultSink(handle, maxBytes, write) {
  return {
    maxBytes,
    write(chunk) {
      if (!isUint8Array(chunk)) throw new TypeError('chunk must be a Uint8Array');
      return SINK_STATUS[write(handle, chunk)];
    },
  };
}

function mcpDispatcher(connector) {
  requireObject('connector', connector);
  for (const name of ['open', 'request', 'requestToolStream', 'notify', 'close']) {
    if (typeof connector[name] !== 'function') throw new TypeError(`connector.${name} must be a function`);
  }
  const connections = new Map();
  const pending = new Map();
  async function close(connection) {
    try { await connector.close(connection); } catch {}
  }
  return async (kind, id, handle, timeoutMs, target, payload, maxBytes) => {
    if (kind === 'close') {
      const connection = connections.get(id);
      connections.delete(id);
      return close(connection);
    }
    if (kind === 'abort') {
      const controller = pending.get(id);
      pending.delete(id);
      controller?.abort();
      return;
    }
    function finish(code, ...response) {
      const accepted = native.completeMcp(handle, code, ...response);
      if (accepted) pending.delete(id);
      return accepted;
    }
    try {
      if (kind === 'open') {
        const { status, connection } = await connector.open({
          purpose: MCP_PURPOSES[target], requestedEra: MCP_ERAS[payload], timeoutMs,
        });
        const code = enumCode(MCP_OPEN, 'open status', status);
        if (code === MCP_OPEN.ok && connection == null) throw new TypeError('open requires a connection');
        const accepted = finish(code);
        if (code === MCP_OPEN.ok) {
          if (accepted) connections.set(id, connection);
          else await close(connection);
        }
        return;
      }
      const controller = new AbortController();
      pending.set(id, controller);
      const context = { connection: connections.get(target), timeoutMs, signal: controller.signal };
      if (kind === 'notify') {
        const status = await connector.notify({ ...context, notificationJson: payload });
        finish(enumCode(MCP_NOTIFY, 'notify status', status));
      } else if (kind === 'requestToolStream') {
        const sink = resultSink(handle, maxBytes, native.writeMcp);
        const status = await connector.requestToolStream({ ...context, requestJson: payload, sink });
        finish(enumCode(MCP_EXCHANGE, 'exchange status', status));
      } else {
        const { status, httpStatus, body } = await connector.request({ ...context, requestJson: payload });
        const code = enumCode(MCP_EXCHANGE, 'exchange status', status);
        if (code === MCP_EXCHANGE.response) {
          if (!Number.isInteger(httpStatus) || httpStatus < 0 || httpStatus > 0xffffffff || !isUint8Array(body)) {
            throw new TypeError('response requires a uint32 httpStatus and Uint8Array body');
          }
          finish(code, httpStatus, body);
        } else finish(code);
      }
    } catch {
      finish(kind === 'open' ? MCP_OPEN.fatal : kind === 'notify' ? MCP_NOTIFY.failed : MCP_EXCHANGE.fatal);
    }
  };
}

function mcpServers(servers) {
  if (!Array.isArray(servers)) throw new TypeError('MCP servers must be an array');
  return Array.from(servers, (server) => {
    requireObject('MCP server', server);
    const { transport, negotiationPolicy, namespace, clientName, clientVersion, timeoutMs, connector,
      protocolLimits, serverBindingIdentity, configurationFingerprint } = server;
    if (typeof timeoutMs !== 'number') throw new TypeError('timeoutMs must be a number');
    if (!Number.isInteger(timeoutMs) || timeoutMs < 0 || timeoutMs > 0xffffffff) {
      throw new RangeError('timeoutMs must fit in a uint32');
    }
    return {
      transport: enumCode(MCP_TRANSPORTS, 'transport', transport),
      negotiationPolicy: enumCode(MCP_POLICIES, 'negotiationPolicy', negotiationPolicy),
      namespace: requireString('namespace', namespace),
      clientName: requireString('clientName', clientName),
      clientVersion: requireString('clientVersion', clientVersion),
      timeoutMs, dispatch: mcpDispatcher(connector), protocolLimits, serverBindingIdentity, configurationFingerprint,
    };
  });
}

function mcpSelectors(selection) {
  requireObject('mcpSelection', selection);
  if (!Array.isArray(selection.selectors)) throw new TypeError('selectors must be an array');
  return Array.from(selection.selectors, (selector) => {
    requireObject('MCP selector', selector);
    return { serverBindingIdentity: selector.serverBindingIdentity, toolName: requireString('toolName', selector.toolName) };
  });
}

function catalogQuery(query) {
  requireObject('query', query);
  const {
    workspaceRoot, workspaceHome = '', workspaceEpoch = '', additionalSources = [],
    defaultUserSourcePriority = 0, defaultWorkspaceSourcePriority = 0,
  } = query;
  if (!Array.isArray(additionalSources)) throw new TypeError('additionalSources must be an array');
  return {
    workspaceRoot: requireString('workspaceRoot', workspaceRoot),
    workspaceHome: requireString('workspaceHome', workspaceHome),
    workspaceEpoch: requireString('workspaceEpoch', workspaceEpoch),
    defaultUserSourcePriority: int32('defaultUserSourcePriority', defaultUserSourcePriority),
    defaultWorkspaceSourcePriority: int32('defaultWorkspaceSourcePriority', defaultWorkspaceSourcePriority),
    additionalSources: Array.from(additionalSources, (source) => {
      requireObject('skill source', source);
      const { scope, root, sourceInstanceId, priority = 0, skillNamespace = '' } = source;
      return {
        scopeCode: enumCode(SKILL_SCOPES, 'scope', scope),
        root: requireString('root', root),
        sourceInstanceId: requireString('sourceInstanceId', sourceInstanceId),
        priority: int32('priority', priority),
        skillNamespace: requireString('skillNamespace', skillNamespace),
      };
    }),
  };
}

function copySkillPolicy(policy) {
  requireObject('skillPolicy', policy);
  const { grantedSkillIds, grantedSkillStates } = policy;
  if (!Array.isArray(grantedSkillIds)) throw new TypeError('grantedSkillIds must be an array');
  const ids = Array.from(grantedSkillIds, (id) => requireString('skill id', id));
  if (grantedSkillStates === undefined) return { grantedSkillIds: ids };
  if (!Array.isArray(grantedSkillStates)) throw new TypeError('grantedSkillStates must be an array');
  return {
    grantedSkillIds: ids,
    grantedSkillStates: Uint32Array.from(grantedSkillStates, (state) => enumCode(SKILL_STATES, 'skill state', state)),
  };
}

function skillInput(input) {
  requireObject('skill input', input);
  const { skillId, catalogRevision, argumentsJson = '' } = input;
  return {
    skillId: requireString('skillId', skillId),
    catalogRevision: requireString('catalogRevision', catalogRevision),
    argumentsJson: requireString('argumentsJson', argumentsJson),
  };
}

function transcriptStatus({ transcriptOutcomeCode, transcriptErrorCode }) {
  return {
    transcriptOutcome: TRANSCRIPT_OUTCOMES[transcriptOutcomeCode] || String(transcriptOutcomeCode),
    transcriptError: Object.hasOwn(TRANSCRIPT_ERRORS, transcriptErrorCode)
      ? TRANSCRIPT_ERRORS[transcriptErrorCode] : String(transcriptErrorCode),
  };
}

function streamTool(spec) {
  requireObject('host stream tool', spec);
  const { name, description = name, inputSchema = { type: 'object', properties: {} }, handler } = spec;
  requireString('name', name);
  requireString('description', description);
  requireObject('inputSchema', inputSchema);
  if (typeof handler !== 'function') throw new TypeError('stream tool handler must be a function');
  return { name, description, inputSchema, handler };
}

function finishStream(finish, result) {
  requireObject('stream result', result);
  const { status, media, detail } = result;
  const code = enumCode(HOST_STATUS, 'stream status', status);
  if (code === HOST_OK) {
    if (detail !== undefined) throw new TypeError('a successful stream cannot include detail');
    finish(code, '', enumCode(HOST_MEDIA, 'stream media', media));
  } else {
    if (media !== undefined) throw new TypeError('only a successful stream can include media');
    finish(code, detail === undefined ? '' : requireString('detail', detail));
  }
}

class Runtime {
  constructor({ tools = DEFAULT_TOOLS, hostTools = [], library, preview = false, settings = {}, sessionsDir,
    mcpServers: servers = [], mcpCatalogLimits, hostStreamTools = [], processPlugins = [],
    enableTeams = false, progressUpdates = false } = {}) {
    if (typeof preview !== 'boolean') throw new TypeError('preview must be a boolean');
    if (typeof enableTeams !== 'boolean') throw new TypeError('enableTeams must be a boolean');
    if (typeof progressUpdates !== 'boolean') throw new TypeError('progressUpdates must be a boolean');
    if (!Array.isArray(hostStreamTools)) throw new TypeError('hostStreamTools must be an array');
    if (!Array.isArray(processPlugins)) throw new TypeError('processPlugins must be an array');
    const sources = Array.from(processPlugins, (source) => {
      requireObject('process plugin', source);
      return { root: requireString('root', source.root), layerCode: enumCode(PLUGIN_LAYERS, 'layer', source.layer) };
    });
    const processSettings = runtimeSettings(settings, sessionsDir);
    if (preview) tools = [...new Set([...tools, 'ExecuteCode'])];
    const unknown = tools.filter((name) => !BUILTIN_TOOLS.includes(name));
    if (unknown.length) throw new Error(`unknown built-in tools: ${unknown.join(', ')}`);
    this._native = loadNative(library);
    this.tools = [...tools];
    this.hostTools = [...hostTools];
    this.hostStreamTools = Array.from(hostStreamTools, streamTool);
    this.sessions = new Set();
    const descriptor = (hostTool) => ({
      name: hostTool.name,
      description: hostTool.description,
      schema: JSON.stringify(hostTool.inputSchema),
    });
    const dispatch = (kind, handle, index, args, sessionId, runId, jobId, maxBytes) => {
      const context = { sessionId, runId, jobId: jobId === '' ? null : jobId };
      if (kind === 'stream') context.sink = resultSink(handle, maxBytes, native.writeHost);
      this._dispatchTool(handle, index, args, context);
    };
    this._handle = coreCall('runtime.create', this._native.runtimeCreate, this.tools, this.hostTools.map(descriptor),
      dispatch, preview, processSettings, {
        worker: !isMainThread, servers: mcpServers(servers), mcpCatalogLimits, processPlugins: sources,
        hostStreamTools: this.hostStreamTools.map(descriptor),
        enableTeams: enableTeams ? 1n : 0n,
        progressUpdates: progressUpdates ? 1n : 0n,
      });
  }

  _dispatchTool(handle, index, args, context) {
    const answer = once(handle, HOST_FAILED);
    const session = this._sessionOf(context);
    if (!session) return answer(HOST_FAILED, 'session closing');
    const run = context.jobId === null && session._active && session._active.runId === context.runId ? session._active : null;
    if (wasAborted(run)) return answer(HOST_FAILED, TOOL_NOT_STARTED);
    const { signal, finish } = waitingCall(run ? run.waiting : session._waiting, answer, HOST_FAILED, TOOL_OUTCOME_UNKNOWN);
    const hostTool = context.sink ? this.hostStreamTools[index] : this.hostTools[index];
    let started;
    try {
      started = Promise.resolve(hostTool.handler(args ? JSON.parse(args) : {}, { ...context, signal }));
    } catch (error) {
      started = Promise.reject(error);
    }
    started
      .then((value) => {
        if (signal.aborted) return;
        if (context.sink) return finishStream(finish, value);
        finish(HOST_OK, typeof value === 'string' ? value : toJson(value, `${hostTool.name} result`));
      })
      .catch((error) => finish(HOST_FAILED, error instanceof ToolError && typeof error.message === 'string' ? error.message : errorText(error)))
      // Last resort: the call is answered whatever went wrong above; once()
      // ignores a second answer.
      .catch(() => finish(HOST_FAILED, 'Error'));
  }

  _sessionOf({ sessionId }) {
    for (const session of this.sessions) if (session._sessionId === sessionId) return session;
    return null;
  }

  /** Create a Session; see README.md for the options. */
  session(model, options = {}) {
    return new Session(this, model, options);
  }

  restoreSession({ checkpoint, ...options } = {}) {
    if (!isUint8Array(checkpoint) || checkpoint.length === 0) throw new TypeError('checkpoint must be a non-empty Uint8Array');
    const unknown = Object.keys(options).find((name) => options[name] !== undefined && !RESTORE_OPTIONS.includes(name));
    if (unknown !== undefined) throw new TypeError(`restoreSession has no option ${unknown}`);
    return new Session(this, undefined, options, new Uint8Array(checkpoint));
  }

  close() {
    if (!this._handle) return;
    if (this.sessions.size) coreCall('runtime.destroy', this._native.runtimeCheckClose, this._handle);
    for (const session of [...this.sessions]) session.close();
    coreCall('runtime.destroy', this._native.runtimeDestroy, this._handle);
    this._handle = null;
  }

  async resolveWorkspaceSkillCatalog(query) {
    const request = catalogQuery(query);
    const { catalog, descriptor } = await coreCall('skill.resolve_catalog', this._native.skillResolveCatalog,
      this._handle, request);
    try {
      return { catalog, descriptor: JSON.parse(descriptor) };
    } catch (error) {
      this.releaseSkillCatalog(catalog);
      throw error;
    }
  }

  releaseSkillCatalog(catalog) {
    coreCall('skill.release_catalog', this._native.skillReleaseCatalog, this._handle, catalog);
  }

  setSkillOverrides(request) {
    requireObject('skill overrides', request);
    return JSON.parse(coreCall('skill.set_overrides', this._native.skillSetOverrides,
      this._handle, toJson(request, 'setSkillOverrides request')));
  }

  connectConfigured(request) {
    return JSON.parse(this._native.runtimeConnectConfigured(this._handle, toJson(request, 'configured MCP request')));
  }

  describeMcp() {
    return JSON.parse(coreCall('mcp.describe', this._native.runtimeDescribeMcp, this._handle));
  }

  async refreshMcp() {
    return coreCall('mcp.refresh', this._native.runtimeRefreshMcp, this._handle);
  }

  async applyMcpConfiguration(configuration) {
    requireObject('MCP configuration', configuration);
    const desiredRevision = uint64('desiredRevision', configuration.desiredRevision);
    const { dispositionCode, ...report } = await coreCall('mcp.apply_configuration',
      this._native.runtimeApplyMcpConfiguration, this._handle, { desiredRevision, servers: mcpServers(configuration.servers) });
    return { disposition: ['applied', 'superseded', 'rejected'][dispositionCode - 1], ...report };
  }

  listSessions(request) {
    return JSON.parse(this._native.runtimeTranscriptListSessions(this._handle, toJson(request, 'listSessions request')));
  }

  readMessages(request) {
    return JSON.parse(this._native.runtimeTranscriptReadMessages(this._handle, toJson(request, 'readMessages request')));
  }

  async exportSession(request) {
    return JSON.parse(await coreCall('transcript.export_session', this._native.runtimeTranscriptExportSession,
      this._handle, toJson(request, 'exportSession request')));
  }

  async importSession(request) {
    return JSON.parse(await coreCall('transcript.import_session', this._native.runtimeTranscriptImportSession,
      this._handle, toJson(request, 'importSession request')));
  }

  importProgress(request) {
    return JSON.parse(coreCall('transcript.import_progress', this._native.runtimeTranscriptImportProgress,
      this._handle, toJson(request, 'importProgress request')));
  }

  resolveSessionId(request) {
    return JSON.parse(coreCall('transcript.resolve_session_id', this._native.runtimeTranscriptResolveSessionId,
      this._handle, toJson(request, 'resolveSessionId request')));
  }

  renameSession(request) {
    return JSON.parse(this._native.runtimeTranscriptRenameSession(this._handle, toJson(request, 'renameSession request')));
  }

  setArchived(request) {
    return JSON.parse(this._native.runtimeTranscriptSetArchived(this._handle, toJson(request, 'setArchived request')));
  }

  migrateSessions(request) {
    return JSON.parse(this._native.runtimeTranscriptMigrateSessions(this._handle, toJson(request, 'migrateSessions request')));
  }

  sessionOccupancy(request) {
    return JSON.parse(this._native.runtimeTranscriptSessionOccupancy(this._handle, toJson(request, 'sessionOccupancy request')));
  }

  requestHandoff(request) {
    return JSON.parse(this._native.runtimeTranscriptRequestHandoff(this._handle, toJson(request, 'requestHandoff request')));
  }

  deleteSession(request) {
    return JSON.parse(this._native.runtimeTranscriptDeleteSession(this._handle, toJson(request, 'deleteSession request')));
  }

  describeDirectories() {
    return JSON.parse(this._native.runtimeDescribeDirectories(this._handle, '{}'));
  }
}

class Session {
  constructor(runtime, model, options = {}, checkpoint = null) {
    const {
      provider = 'anthropic',
      apiKey,
      baseUrl = '',
      workspace = '.',
      workspaceHome = '',
      skillCatalog,
      skillPolicy,
      mcpSelection,
      team,
      newSessionId = '',
      savedSessionId,
      initialGoalJson = '',
      persistTranscript = savedSessionId !== undefined,
      autoTitle = undefined,
      syncGate = false,
      diagnosticEvents = false,
      extendedEvents = false,
      backgroundHostTools = true,
      durableBudget,
      runJournalMode = 'ephemeral',
      limits,
      hasPendingInput,
      tools,
      permissionMode = 'default',
      shell = 'disabled',
      openaiProtocol,
      allow = [],
      ask = [],
      deny = [],
      modelCapabilities = [],
      promptProfile,
      webSearch,
      onEvent,
      onUiRequest,
    } = options;
    const capabilities = copyCapabilities(modelCapabilities);
    const backend = webSearchBackend(webSearch);
    const profile = promptProfile == null ? null : copyPromptProfile(promptProfile);
    if (typeof persistTranscript !== 'boolean') {
      throw new TypeError('persistTranscript must be a boolean');
    }
    if (savedSessionId !== undefined) {
      if (typeof savedSessionId !== 'string' || savedSessionId === '') throw new TypeError('savedSessionId must be a non-empty string');
      if (newSessionId) throw new TypeError('savedSessionId and newSessionId cannot be used together');
      if (!persistTranscript) throw new TypeError('savedSessionId needs persistTranscript');
    }
    if (autoTitle !== undefined && autoTitle !== null && typeof autoTitle !== 'boolean') {
      throw new TypeError('autoTitle must be a boolean');
    }
    const autoTitleCode = (autoTitle === undefined || autoTitle === null)
      ? AUTO_TITLE_DEFAULT
      : (autoTitle ? AUTO_TITLE_ON : AUTO_TITLE_OFF);
    if (typeof syncGate !== 'boolean') throw new TypeError('syncGate must be a boolean');
    if (typeof diagnosticEvents !== 'boolean' || typeof extendedEvents !== 'boolean') {
      throw new TypeError('diagnosticEvents and extendedEvents must be booleans');
    }
    if (typeof backgroundHostTools !== 'boolean') {
      throw new TypeError('backgroundHostTools must be a boolean');
    }
    if (hasPendingInput !== undefined && typeof hasPendingInput !== 'function') {
      throw new TypeError('hasPendingInput must be a function');
    }
    this._hasPendingInput = hasPendingInput;
    if (!(provider in PROVIDERS)) throw new Error(`provider must be one of ${Object.keys(PROVIDERS).join(', ')}`);
    const permissionCode = permissionModeCode(permissionMode);
    if (permissionCode === null) throw new Error(`permissionMode must be one of ${Object.keys(PERMISSION_MODES).join(', ')}`);
    if (!(shell in SHELL_POLICIES)) throw new Error(`shell must be one of ${Object.keys(SHELL_POLICIES).join(', ')}`);
    let protocol = 0;
    if (openaiProtocol === 'responses') {
      if (provider !== 'openai') throw new Error("openaiProtocol applies to provider 'openai' only");
      protocol = OPENAI_PROTOCOL_RESPONSES;
    } else if (openaiProtocol && openaiProtocol !== 'chat_completions') {
      throw new Error('openaiProtocol must be chat_completions or responses');
    }
    let key = apiKey;
    if (key === undefined) {
      for (const name of [...API_KEY_ENV[provider], 'METACODES_API_KEY']) {
        if (process.env[name]) { key = process.env[name]; break; }
      }
    }
    if (backend && !key) throw new Error("webSearch needs the Session's apiKey");
    let selected = tools;
    if (!selected) {
      selected = [...runtime.tools, ...runtime.hostTools.map((hostTool) => hostTool.name),
        ...runtime.hostStreamTools.map((hostTool) => hostTool.name)];
      if (shell === 'disabled') selected = selected.filter((name) => !SHELL_TOOLS.includes(name));
    }
    this.runtime = runtime;
    this.model = model;
    this._native = runtime._native;
    this._onEvent = onEvent;
    this._onUiRequest = onUiRequest;
    this._nextRunId = 1n;
    this._nextInputId = 1n;
    this._nextCompactId = 1n;
    this._compactId = null;
    this._compactAbortRetry = null;
    this._active = null;
    this._waiting = new Set();
    this._constraintCallbacks = new Map();
    this._nextConstraintId = 1;
    const output = { restoreReport: null };
    this._handle = coreCall(checkpoint ? 'session.restore' : 'session.create', this._native.sessionCreate,
      runtime._handle,
      {
        provider: PROVIDERS[provider],
        protocol,
        permissionMode: permissionCode,
        shell: SHELL_POLICIES[shell],
        apiKey: key || '',
        baseUrl,
        workspaceRoot: path.resolve(workspace),
        workspaceHome: workspaceHome ? path.resolve(workspaceHome) : '',
        skillCatalog,
        skillPolicy: skillPolicy === undefined ? undefined : copySkillPolicy(skillPolicy),
        mcpSelection: mcpSelection === undefined ? undefined : mcpSelectors(mcpSelection),
        team: team === undefined ? undefined : teamConfig(team),
        newSessionId,
        savedSessionId,
        initialGoalJson,
        persistTranscript: persistTranscript ? 1 : 0,
        autoTitleCode,
        syncGateCode: syncGate ? SYNC_GATE_ON : SYNC_GATE_OFF,
        callbackFlags: (diagnosticEvents ? 1 : 0) | (extendedEvents ? 2 : 0) | (backgroundHostTools ? 4 : 0),
        pendingInputEnabled: hasPendingInput ? 1 : 0,
        model,
        checkpoint,
        limits,
        durableBudget,
        runJournalMode: enumCode(RUN_JOURNAL_MODES, 'runJournalMode', runJournalMode),
        tools: selected,
        allow,
        ask,
        deny,
        modelCapabilities: capabilities,
        promptProfile: profile,
      },
      (kind, a, b) => this._dispatch(kind, a, b),
      output,
    );
    try {
      this.restoreReport = output.restoreReport === null ? null : JSON.parse(output.restoreReport);
      if (checkpoint) {
        const restored = this._native.sessionDescribe(this._handle);
        this.model = JSON.parse(restored).model;
        this._nextRunId = BigInt(/"last_run_id":\s*(\d+)/.exec(restored)[1]) + 1n;
        this._nextCompactId = BigInt(/"last_compact_id":\s*(\d+)/.exec(restored)[1]) + 1n;
      }
      if (runtime.hostTools.length || runtime.hostStreamTools.length) this._sessionId = this.describe().session_id;
      if (backend) {
        this._native.sessionSetRoute(this._handle, JSON.stringify({
          provider_kind_code: PROVIDERS[provider],
          protocol_kind_code: protocol,
          base_url: baseUrl,
          api_key: key,
          model: this.model,
          web_search: backend,
        }));
      }
    } catch (error) {
      this._native.sessionDestroy(this._handle);
      this._handle = null;
      throw error;
    }
    runtime.sessions.add(this);
  }

  _dispatch(kind, a, b) {
    if (kind === 'event') {
      this._event(a, b);
    } else if (kind === 'ui') {
      this._uiRequest(a, b);
    } else if (kind === 'done') {
      this._done(a);
    } else if (kind === 'constraint_release') {
      this._constraintCallbacks.delete(a);
    } else if (kind === 'request_gate') {
      const finish = once(a, 2);
      try {
        const callback = this._constraintCallbacks.get(b.constraintId);
        if (!callback) throw new Error('request gate context is unavailable');
        const allowed = callback(b);
        if (typeof allowed !== 'boolean') {
          if (allowed && typeof allowed.then === 'function') Promise.resolve(allowed).catch(() => {});
          throw new TypeError('requestGate must return a synchronous boolean');
        }
        finish(allowed ? 1 : 0, '');
      } catch (error) {
        if (this._active && this._active.runId === b.runId) this._active.error = this._active.error || error;
        else this._idleCallbackError = this._idleCallbackError || error;
        finish(2, '');
      }
    } else if (kind === 'run_thread_hold') {
      try {
        this._runThreadHook(b);
      } catch (error) {
        if (this._active && !this._active.error) this._active.error = error;
      }
      once(a, 0)(0, '');
    } else if (kind === 'pending_input') {
      const finish = once(a, 2);
      try {
        const pending = this._hasPendingInput(b);
        if (typeof pending !== 'boolean') throw new TypeError('hasPendingInput must return a boolean');
        finish(pending ? 1 : 0, '');
      } catch (error) {
        if (this._active && !this._active.error) this._active.error = error;
        finish(2, '');
      }
    }
  }

  _event(json, isRunEvent = true) {
    const active = isRunEvent ? this._active : null;
    let event;
    try {
      event = JSON.parse(json);
    } catch (error) {
      return;
    }
    const keys = Object.keys(event);
    if (active && keys.length === 1) active.state.observe(keys[0], event[keys[0]]);
    for (const listener of [this._onEvent, active && active.onEvent]) {
      if (!listener) continue;
      try {
        listener(event);
      } catch (error) {
        // A broken listener must not poison the Session: stop the Run and
        // reject its Promise once AgentCore has returned.
        if (active) {
          if (!active.error) active.error = error;
          this.abort();
        }
      }
    }
  }

  _uiRequest(handle, json) {
    const answer = once(handle, UI_UNAVAILABLE);
    const run = this._active;
    if (wasAborted(run)) return answer(UI_CANCELLED, '');
    if (!this._onUiRequest) return answer(UI_UNAVAILABLE, '');
    const { signal, finish } = waitingCall(run ? run.waiting : this._waiting, answer, UI_CANCELLED, '');
    let request;
    try {
      const data = JSON.parse(json);
      request = 'ask_question' in data
        ? new UiRequest('ask_question', { questions: data.ask_question }, signal)
        : new UiRequest('permission', data.permission || data, signal);
    } catch (error) {
      return finish(UI_UNAVAILABLE, '');
    }
    Promise.resolve()
      .then(() => (wasAborted(run) ? null : this._onUiRequest(request)))
      .then((response) => {
        if (response === UI_CANCELLED || response === UI_UNRENDERABLE) return finish(response, '');
        if (response == null || wasAborted(run)) return finish(UI_UNAVAILABLE, '');
        return finish(UI_ANSWERED, toJson(response, 'onUiRequest answer'));
      })
      .catch((error) => {
        if (run && !wasAborted(run) && !run.error) run.error = error;
        finish(UI_UNAVAILABLE, '');
      });
  }

  _done(outcome) {
    const active = this._active;
    this._active = null;
    if (!active) return;
    if (outcome.status === 0 && active.runId >= this._nextRunId) this._nextRunId = active.runId + 1n;
    if (active.error) return active.reject(active.error);
    if (outcome.status !== 0) {
      return active.reject(new AgentCoreError('session.run_input', outcome.status, outcome.statusName, outcome.diagnostic));
    }
    active.resolve({
      runId: active.runId,
      text: active.state.finalText,
      stopReason: STOP_REASONS[outcome.stopReasonCode] || String(outcome.stopReasonCode),
      turns: outcome.turns,
      toolCalls: outcome.toolCalls,
      usage: active.state.usage,
      segments: active.state.segments,
      inputAccepted: outcome.inputAccepted,
      inputAdopted: outcome.inputAdopted,
      modelError: active.state.modelError,
      ...transcriptStatus(outcome),
      checkpointOutcome: CHECKPOINT_OUTCOMES[outcome.checkpointOutcomeCode] || String(outcome.checkpointOutcomeCode),
      compactionRecommended: outcome.compactionRecommended,
      durableUsageBytes: outcome.durableUsageBytes,
      requiredCheckpointBytes: outcome.requiredCheckpointBytes,
    });
  }

  /**
   * Run one prompt to completion. Every request is sent once more by itself
   * when its stream breaks off without an answer before any tool call started;
   * `streamRetryBudget` (0 to 8, default 0) is how many more times the Run may
   * send a request again after that. Each retry ends its segment `discarded`,
   * takes back any thinking with a `thinking_discarded` event, and emits
   * `retry_notice` before waiting a cancellable 1000 ms then 3000 ms backoff.
   * @returns {Promise<{runId: bigint, text: string, stopReason: string, turns: number, toolCalls: number, usage: object, segments: object[]}>}
   */
  run(prompt, options = {}) {
    return this._runInput(prompt, RUN_INPUT_TEXT, options).result;
  }

  continueHistory(options = {}) {
    return this._runInput('', RUN_INPUT_CONTINUE_HISTORY, options).result;
  }

  async runSkill(input, options = {}) {
    requireObject('Run options', options);
    return this._runInput(input, RUN_INPUT_SKILL, options).result;
  }

  async continueGoal(options = {}) {
    requireObject('Run options', options);
    return this._runInput('', RUN_INPUT_GOAL_CONTINUATION, options).result;
  }

  _runInput(prompt, kindCode, {
    runId, timeContext = 'system', utcOffsetMinutes = 0,
    maxTurns, streamRetryBudget = 0, onEvent, constraints, requestGate, contextBlocks = [],
  } = {}) {
    const refuse = (error) => ({ run: null, result: Promise.reject(error) });
    let input;
    let blocks;
    let timeContextCode;
    try {
      if (runId !== undefined) uint64('runId', runId);
      timeContextCode = enumCode(TIME_CONTEXTS, 'timeContext', timeContext);
      int32('utcOffsetMinutes', utcOffsetMinutes);
      if (kindCode === RUN_INPUT_SKILL) input = skillInput(prompt);
      else input = Array.isArray(prompt) ? inputParts(prompt) : String(prompt);
      blocks = copyContextBlocks(contextBlocks);
    } catch (error) {
      return refuse(error);
    }
    if (Array.isArray(input)) kindCode = RUN_INPUT_MULTIMODAL;
    if (this._idleCallbackError) {
      const error = this._idleCallbackError; this._idleCallbackError = null;
      return refuse(error);
    }
    if (!this._handle) return refuse(new Error('session is closed'));
    if (this._active) return refuse(new Error('a Run is already active on this session'));
    if (this._compactId !== null) return refuse(new AgentCoreError('session.run_input', 3, 'BUSY'));
    if (runId === undefined && this._nextRunId >= 2n ** 64n) return refuse(new RangeError('the session has used its last Run id'));
    const turns = maxTurns === undefined ? DEFAULT_MAX_TURNS : Number(maxTurns);
    if (!Number.isInteger(turns) || turns < 1 || turns > MAX_TURNS) {
      return refuse(new RangeError(`maxTurns must be between 1 and ${MAX_TURNS}`));
    }
    const budget = Number(streamRetryBudget);
    if (!Number.isInteger(budget) || budget < 0 || budget > MAX_STREAM_RETRY_BUDGET) {
      return refuse(new RangeError(`streamRetryBudget must be between 0 and ${MAX_STREAM_RETRY_BUDGET}`));
    }
    let run = null;
    const result = new Promise((resolve, reject) => {
      const record = {
        runId: runId ?? this._nextRunId++, state: new RunState(), onEvent, resolve, reject, error: null,
        timeContextCode, utcOffsetMinutes, inputIds: new Set(),
        abortRequested: false, started: false, waiting: new Set(),
      };
      let json;
      let token = 0;
      try {
        if (constraints != null || requestGate != null) {
          if (constraints != null && (typeof constraints !== 'object' || Array.isArray(constraints))) throw new TypeError('constraints must be an object');
          if (requestGate != null && typeof requestGate !== 'function') throw new TypeError('requestGate must be a function');
          json = JSON.stringify(constraints || {});
        }
      } catch (error) {
        reject(error);
        return;
      }
      if (requestGate) { token = this._nextConstraintId++; this._constraintCallbacks.set(token, requestGate); }
      run = record;
      this._active = record;
      queueMicrotask(() => this._startRun(record, [input, turns, budget, kindCode, json, token, requestGate ? 1 : 0], blocks));
    });
    return { run, result };
  }

  _startRun(record, args, blocks) {
    const token = args[5];
    if (record.abortRequested || !this._handle) {
      if (token) this._constraintCallbacks.delete(token);
      if (!this._handle) {
        this._active = null;
        record.reject(new Error('session is closed'));
        return;
      }
      this._done({
        status: 0, statusName: 'OK', stopReasonCode: STOP_ABORTED, turns: 0, toolCalls: 0, inputAccepted: 0,
        inputAdopted: 0, transcriptOutcomeCode: 0, transcriptErrorCode: 0, checkpointOutcomeCode: 0,
        compactionRecommended: false, durableUsageBytes: 0n, requiredCheckpointBytes: 0n, diagnostic: '',
      });
      return;
    }
    record.started = true;
    try {
      this._native.sessionRun(this._handle, record.runId, ...args, typeof this._runThreadHook === 'function' ? 1 : 0,
        blocks, record.timeContextCode, record.utcOffsetMinutes);
    } catch (error) {
      if (token) this._constraintCallbacks.delete(token);
      this._active = null;
      record.reject(error);
    }
  }

  /** Run `prompt` and iterate over its events; `stream.result` resolves to the RunResult. */
  stream(prompt, options = {}) {
    const queue = [];
    let wake = null;
    let finished = false;
    let failure = null;
    const push = (event) => {
      queue.push(event);
      if (wake) { wake(); wake = null; }
    };
    const started = this._runInput(prompt, RUN_INPUT_TEXT, { ...options, onEvent: push });
    const result = started.result.then(
      (value) => { finished = true; if (wake) wake(); return value; },
      (error) => { finished = true; failure = error; if (wake) wake(); throw error; },
    );
    result.catch(() => {});
    return {
      result,
      abort: (reason) => this._abortRun(started.run, reason),
      async *[Symbol.asyncIterator]() {
        while (true) {
          if (queue.length) { yield queue.shift(); continue; }
          if (finished) break;
          await new Promise((resolve) => { wake = resolve; });
        }
        if (failure) throw failure;
      },
    };
  }

  /** Ask the active Run to stop; it settles with stopReason 'aborted'. */
  abort(reason) {
    const latest = this._nextRunId - 1n;
    return this._abortRun(this._active ?? (latest > 0n ? { runId: latest } : null), reason);
  }

  _abortRun(run, reason) {
    const code = typeof reason === 'number' ? reason : ABORT_USER_REQUEST;
    if (code !== ABORT_USER_REQUEST && code !== ABORT_TIMEOUT) throw new RangeError('reason must be ABORT_USER_REQUEST or ABORT_TIMEOUT');
    if (!this._handle) return 'INVALID_STATE';
    if (!run) return 'STALE_RUN';
    if (run !== this._active) {
      try {
        return this._native.sessionAbort(this._handle, run.runId, code);
      } catch (error) {
        return error.code;
      }
    }
    run.abortRequested = true;
    const status = run.started ? this._native.sessionAbort(this._handle, run.runId, code) : 'OK';
    const sentAgainOnAdmission = status === 'STALE_RUN';
    const calls = takeCalls(run.waiting);
    for (const call of calls) call.answer();
    for (const call of calls) call.end();
    return sentAgainOnAdmission ? 'OK' : status;
  }

  abortShell(operationId) {
    this._native.sessionAbortShell(this._handle, operationId);
  }

  /** Hand the active Run more user text; returns its acceptance sequence. */
  submit(text, inputId) {
    if (!this._active) throw new Error('no active Run');
    if (inputId === undefined) {
      while (this._active.inputIds.has(this._nextInputId)) this._nextInputId++;
      inputId = this._nextInputId++;
    }
    const sequence = coreCall('session.submit_input', this._native.sessionSubmit,
      this._handle, this._active.runId, uint64('inputId', inputId), String(text));
    this._active.inputIds.add(inputId);
    return sequence;
  }

  async compact(operationId = this._nextCompactId) {
    if (this._active || this._compactId !== null) throw new AgentCoreError('session_control.compact', 3, 'BUSY');
    this._compactId = uint64('operationId', operationId);
    try {
      const result = await coreCall('session_control.compact', this._native.sessionCompact, this._handle, operationId);
      if (operationId >= this._nextCompactId) this._nextCompactId = operationId + 1n;
      const { outcomeCode, transcriptOutcomeCode, transcriptErrorCode, ...fields } = result;
      return {
        ...fields,
        outcome: COMPACT_OUTCOMES[outcomeCode] || String(outcomeCode),
        ...transcriptStatus({ transcriptOutcomeCode, transcriptErrorCode }),
      };
    } finally {
      clearImmediate(this._compactAbortRetry);
      this._compactAbortRetry = null;
      this._compactId = null;
    }
  }

  abortCompact(operationId = this._compactId ?? this._nextCompactId - 1n) {
    uint64('operationId', operationId);
    const current = operationId !== 0n && operationId === this._compactId;
    if (current && this._compactAbortRetry) return;
    const attempt = (retry) => {
      if (retry) this._compactAbortRetry = null;
      try {
        coreCall('session_control.abort_compact', this._native.sessionAbortCompact, this._handle, operationId);
      } catch (error) {
        if (!(error instanceof AgentCoreError)) throw error;
        if (current && (error.code === 'INVALID_ARGUMENT' || error.code === 'INVALID_STATE')) {
          this._compactAbortRetry = setImmediate(attempt, true);
        } else if (!retry) throw error;
      }
    };
    attempt(false);
  }

  updatePermissionRules(rules) {
    if (!rules || typeof rules !== 'object' || Array.isArray(rules)) throw new TypeError('permission rules must be an object');
    if ((this._active && !this._active.started) || this._compactId !== null) {
      throw new AgentCoreError('session_control.update_permission_rules', 3, 'BUSY');
    }
    coreCall('session_control.update_permission_rules', this._native.sessionUpdatePermissionRules, this._handle, rules);
  }

  _idleCall(operation, fn, ...args) {
    if (this._active || this._compactId !== null) throw new AgentCoreError(operation, 3, 'BUSY');
    return coreCall(operation, fn, this._handle, ...args);
  }

  updateMcpSelection(selection) {
    this._idleCall('mcp.update_selection', this._native.sessionUpdateMcpSelection, mcpSelectors(selection));
  }

  bindSkillPolicy(policy, catalog) {
    this._idleCall('skill.bind_policy', this._native.skillBindPolicy, catalog, copySkillPolicy(policy));
  }

  getGoal() {
    return JSON.parse(this._idleCall('goal.get', this._native.goalGet));
  }

  setGoal(request) {
    requireObject('goal', request);
    const { objective, tokenBudget = 0n, ...rest } = request;
    const [unknown] = Object.keys(rest);
    if (unknown !== undefined) throw new TypeError(`setGoal has no field ${unknown}`);
    this._idleCall('goal.set', this._native.goalSet, requireString('objective', objective), uint64('tokenBudget', tokenBudget));
  }

  updateGoal(request) {
    requireObject('goal update', request);
    const { objective, tokenBudget, action, ...rest } = request;
    const [unknown] = Object.keys(rest);
    if (unknown !== undefined) throw new TypeError(`updateGoal has no field ${unknown}`);
    if (objective !== undefined) requireString('objective', objective);
    if (tokenBudget !== undefined) uint64('tokenBudget', tokenBudget);
    const actionCode = action === undefined ? undefined : enumCode(GOAL_ACTIONS, 'action', action);
    this._idleCall('goal.update', this._native.goalUpdate, objective, tokenBudget, actionCode);
  }

  clearGoal() {
    this._idleCall('goal.clear', this._native.goalClear);
  }

  /**
   * Replace the provider credential in place (AgentCore Revision 25). Every
   * request sent afterwards uses it: the next turn of a Run already going, a
   * retry, a compaction, a Skill, a request still waiting for a connection. A
   * request already sent keeps the old key. Callable from this Session's own tool and
   * UI handlers. 1 to 16384 bytes of printable ASCII; anything else throws and
   * keeps the previous key.
   */
  updateCredential(apiKey) {
    this._native.sessionUpdateCredential(this._handle, String(apiKey));
  }

  describe() {
    return JSON.parse(this._native.sessionDescribe(this._handle));
  }

  describeTeam() {
    return JSON.parse(this._idleCall('team.describe', this._native.teamDescribe));
  }

  pollTeam() {
    return JSON.parse(this._idleCall('team.poll', this._native.teamPoll));
  }

  deliverMessage(request) {
    requireObject('deliverMessage request', request);
    return JSON.parse(this._idleCall('team.deliver_message', this._native.teamDeliverMessage, toJson(request, 'deliverMessage request')));
  }

  readInbox(request = {}) {
    requireObject('readInbox request', request);
    return JSON.parse(this._idleCall('team.read_inbox', this._native.teamReadInbox, toJson(request, 'readInbox request')));
  }

  takeSpawn(request = {}) {
    requireObject('takeSpawn request', request);
    return JSON.parse(this._idleCall('team.take_spawn', this._native.teamTakeSpawn, toJson(request, 'takeSpawn request')));
  }

  renameSession(customTitle) {
    if (typeof customTitle !== 'string') throw new TypeError('customTitle must be a string');
    return JSON.parse(this._native.sessionRenameSession(this._handle, JSON.stringify({ custom_title: customTitle })));
  }

  handoff(request) {
    return JSON.parse(this._native.sessionHandoff(this._handle, toJson(request, 'handoff request')));
  }

  setRunPolicy(policy) {
    return JSON.parse(this._native.sessionSetRunPolicy(this._handle, toJson(policy, 'Run policy')));
  }

  pollEvents() {
    this._native.sessionPollEvents(this._handle);
  }

  appendInput(input) {
    this._native.sessionAppendInput(this._handle, typeof input === 'string' ? input : inputParts(input));
  }

  stopBackgroundWork() {
    this._native.sessionStopBackground(this._handle);
    this._endWaiting();
  }

  abortTeamworkInterview(runId) {
    this._native.sessionAbortTeamworkInterview(this._handle, JSON.stringify({ run_id: runId }));
  }

  listJobs() {
    return JSON.parse(this._native.sessionListJobs(this._handle));
  }

  listTasks() {
    return JSON.parse(this._native.sessionListTasks(this._handle));
  }

  exportCheckpoint(options = {}) {
    if (this._active || this._compactId !== null) throw busyError();
    return coreCall('session.export_checkpoint', this._native.sessionExportCheckpoint, this._handle, options);
  }

  exportState(options = {}) {
    if (this._active || this._compactId !== null) throw busyError();
    return coreCall('session.export_state', this._native.sessionExportState, this._handle, options);
  }

  setModel(model) {
    this._native.sessionSetModel(this._handle, model);
    this.model = model;
  }

  setPromptProfile(profile) {
    if (this._active) throw busyError();
    this._native.sessionSetPromptProfile(this._handle, profile === null ? null : copyPromptProfile(profile));
  }

  setPermissionMode(mode) {
    const permissionCode = permissionModeCode(mode);
    if (permissionCode === null) throw new Error(`permissionMode must be one of ${Object.keys(PERMISSION_MODES).join(', ')}`);
    this._native.sessionSetPermissionMode(this._handle, permissionCode);
  }

  /**
   * Drop the user message at `position` and everything after it (AgentCore
   * Revision 27): the next Run takes its place, after exactly the context that
   * preceded it. `position` counts the full history from 1, as
   * `describe().conversation.message_count` counts, so a Run's own message is
   * `message_count + 1` read just before it. Only the Conversation changes;
   * files and other effects of the dropped turns stay. A refused position
   * throws with code `NOT_USER_MESSAGE`, `MESSAGE_POSITION_OUT_OF_RANGE` or
   * `MESSAGE_POSITION_COMPACTED` and changes nothing.
   */
  rewindToUserMessage(position) {
    if (!Number.isSafeInteger(position) || position < 1) throw new TypeError('position must be a positive safe integer');
    this._native.sessionRewindToUserMessage(this._handle, position);
  }

  async stopBackgroundWorkAsync() {
    if (!this._handle) return;
    await this._native.sessionStopBackgroundAsync(this._handle);
    this._constraintCallbacks.clear();
    this._endWaiting();
  }

  async closeAsync() {
    if (!this._handle) return;
    if (this._active && !this._active.started) throw new Error('a Run is active on this session');
    await this._native.sessionDestroyAsync(this._handle);
    this._handle = null;
    this._constraintCallbacks.clear();
    this.runtime.sessions.delete(this);
    this._endWaiting();
  }

  close() {
    if (!this._handle) return;
    if (this._active && !this._active.started) throw new Error('a Run is active on this session');
    this._native.sessionDestroy(this._handle);
    this._constraintCallbacks.clear();
    this._handle = null;
    this.runtime.sessions.delete(this);
    this._endWaiting();
  }

  _endWaiting() {
    for (const call of takeCalls(this._waiting)) call.end();
  }
}

module.exports = {
  ABI_REVISION,
  ABORT_TIMEOUT,
  ABORT_USER_REQUEST,
  AgentCoreError,
  BUILTIN_TOOLS,
  DEFAULT_TOOLS,
  Runtime,
  Session,
  ToolError,
  UI_CANCELLED,
  UI_UNRENDERABLE,
  UiRequest,
  candidateLibraryPaths,
  PERMISSION_MODE_NAMES,
  permissionModeCode,
  tool,
};
