'use strict';
// End-to-end tests of the Node package against the real AgentCore library and
// the addon in prebuilds/. Without them the suite skips, unless
// METACODES_NODE_SDK_REQUIRE_LIB=1, which CI sets so a missing build fails.

const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const { createHash, randomBytes } = require('node:crypto');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const test = require('node:test');

const metacodes = require('..');
const { startMockProvider } = require('./mock_provider');
const { mcpFixture } = require('./mock_mcp');

const addon = path.join(__dirname, '..', 'prebuilds', `${process.platform}-${process.arch}`, 'metacodes.node');
const available = fs.existsSync(addon) && metacodes.candidateLibraryPaths().some((candidate) => fs.existsSync(candidate));
const skip = !available && process.env.METACODES_NODE_SDK_REQUIRE_LIB !== '1'
  ? 'addon or AgentCore library not built; see README.md'
  : false;

function workspace(t) {
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'metacodes-node-')));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  return root;
}

async function withProvider(t, script) {
  const provider = await startMockProvider(script);
  t.after(() => provider.close());
  return provider;
}

function open(t, runtimeOptions, provider, root, sessionOptions = {}) {
  const runtime = new metacodes.Runtime(runtimeOptions);
  t.after(() => runtime.close());
  const session = runtime.session('mock-model', {
    baseUrl: provider.baseUrl, apiKey: 'test-key', workspace: root, ...sessionOptions,
  });
  return { runtime, session };
}

test('a permission request exposes its optional reason, absent for other requests', () => {
  const { UiRequest } = metacodes;
  const credential = new UiRequest('permission', { request_id: 'r1', policy_generation: 1, reason: 'credential_to_file' });
  assert.equal(credential.reason, 'credential_to_file');
  assert.equal(credential.allowOnce().permission, 'allow_once');
  const plain = new UiRequest('permission', { request_id: 'r2', policy_generation: 1 });
  assert.equal(plain.reason, undefined);
});

test('permission mode names map to their wire codes', () => {
  const rows = fs.readFileSync(path.join(__dirname, '../../../tests/contract/abi/permission_modes.tsv'), 'utf8').trimEnd().split(/\r?\n/).slice(1);
  for (const row of rows) {
    const [name, kernelCode, , code, canonical] = row.split('\t');
    assert.equal(metacodes.permissionModeCode(name), Number(code) || null, name);
    if (Number(kernelCode)) assert.equal(metacodes.PERMISSION_MODE_NAMES[kernelCode], canonical, name);
  }
  assert.equal(metacodes.ABI_REVISION, 40);
  assert.equal(metacodes.permissionModeCode('accept-edits'), 2);
  assert.equal(metacodes.permissionModeCode('bypass'), 5);
  assert.equal(metacodes.permissionModeCode('prompt'), 1);
  assert.equal(metacodes.permissionModeCode('plan'), null);
  for (const [code, name] of Object.entries(metacodes.PERMISSION_MODE_NAMES)) {
    assert.equal(metacodes.permissionModeCode(name), Number(code));
  }
});

test('a missing library names how to install the SDK again', { skip }, () => {
  const missing = path.join(os.tmpdir(), 'metacodes-missing', 'libmetask_agentcore.so');
  const script = 'try { new (require(process.argv[1]).Runtime)({ library: process.argv[2] }); }'
    + ' catch (error) { process.stdout.write(JSON.stringify({ code: error.code, message: error.message })); }';
  const child = spawnSync(process.execPath, ['-e', script, path.join(__dirname, '..'), missing], { encoding: 'utf8' });
  assert.equal(child.status, 0, child.stderr);
  const error = JSON.parse(child.stdout);
  assert.equal(error.code, 'LIBRARY_NOT_FOUND');
  for (const hint of ['METACODES_AGENTCORE_LIB', 'scripts/install.sh --sdk <AgentCore bundle>', '--dev --with-sdk', 'install.ps1 -Sdk <AgentCore bundle>']) {
    assert.ok(error.message.includes(hint), error.message);
  }
});

test('shared permission names reach session creation and control', { skip }, (t) => {
  const root = workspace(t);
  const runtime = new metacodes.Runtime({ tools: [] });
  t.after(() => runtime.close());
  const session = runtime.session('mock-model', { apiKey: 'test-key', workspace: root });
  const rows = fs.readFileSync(path.join(__dirname, '../../../tests/contract/abi/permission_modes.tsv'), 'utf8').trimEnd().split(/\r?\n/).slice(1);
  for (const row of rows) {
    const [name, , , code] = row.split('\t');
    if (Number(code)) {
      const created = runtime.session('mock-model', { apiKey: 'test-key', workspace: root, permissionMode: name });
      const expected = { 1: 'default', 2: 'accept_edits', 3: 'auto', 4: 'dont_ask', 5: 'full_access' }[code];
      assert.equal(created.describe().permission_mode, expected, name);
      session.setPermissionMode(name);
      assert.equal(session.describe().permission_mode, expected, name);
      created.close();
    } else {
      assert.throws(() => runtime.session('mock-model', { permissionMode: name }), /permissionMode/);
      assert.throws(() => session.setPermissionMode(name), /permissionMode/);
    }
  }
});

test('preview must be enabled before a preview tool enters the native runtime', { skip }, async (t) => {
  assert.throws(() => new metacodes.Runtime({ tools: ['ExecuteCode'] }), /PreviewFeatureDisabled/);
  const provider = await withProvider(t, [
    ['tool', 'ExecuteCode', { code: '40 + 2' }],
    ['echo'],
  ]);
  const { session } = open(t, { tools: [], preview: true }, provider, workspace(t), { permissionMode: 'full_access' });
  const result = await session.run('compute with preview');
  assert.match(result.text, /"value":42/);
  assert.ok(provider.requests[0].tools.some((tool) => tool.name === 'ExecuteCode'));
});

test('state initialization preserves Goal usage and a rejected import leaves the id available', { skip }, async (t) => {
  const provider = await withProvider(t, [['text', 'continued']]);
  const root = workspace(t);
  const runtime = new metacodes.Runtime({ tools: [] });
  t.after(() => runtime.close());
  const goal = { id: '0123456789abcdef01234567', objective: 'imported goal', status: 'active',
    token_budget: null, tokens_used: 10, time_used_ms: 42, created_at_ms: 1, updated_at_ms: 2 };
  const options = { apiKey: 'test-key', workspace: root, baseUrl: provider.baseUrl, newSessionId: goal.id };
  assert.throws(() => runtime.session('mock-model', { ...options, initialGoalJson: JSON.stringify({ goal: { ...goal, tokens_used: -1 } }) }), (error) => error.code === 'INVALID_ARGUMENT');
  const session = runtime.session('mock-model', { ...options, initialGoalJson: JSON.stringify({ goal }) });
  const events = [];
  const result = await session.run('continue', { onEvent: (event) => events.push(event) });
  const updated = events.filter((event) => event.goal_updated).at(-1).goal_updated;
  assert.equal(session.describe().session_id, goal.id);
  assert.equal(updated.id, goal.id);
  assert.equal(updated.created_at_ms, 1);
  assert.equal(updated.tokens_used, 10 + result.usage.input_tokens + result.usage.output_tokens - result.usage.cache_read_input_tokens);
  assert.ok(updated.time_used_ms >= 42);
  assert.equal(provider.requests.length, 1);
});

function writeSkill(root, name, content, source = '.agents') {
  const directory = path.join(root, source, 'skills', name);
  fs.mkdirSync(directory, { recursive: true });
  fs.writeFileSync(path.join(directory, 'SKILL.md'),
    `---\nname: ${name}\ndescription: Test ${name}\narguments: [target]\n---\n${content} $target\n`);
}

function coreError(code) {
  return (error) => error instanceof metacodes.AgentCoreError && error.code === code;
}

test('a Skill Run uses the granted snapshot until an idle rebind replaces it', { skip }, async (t) => {
  const provider = await withProvider(t, [['text', 'reviewed'], ['text', 'updated'], ['text', 'restored']]);
  const root = workspace(t);
  writeSkill(root, 'review', 'FIRST_REVIEW');
  writeSkill(root, 'deploy', 'NEVER_DEPLOY');
  const runtime = new metacodes.Runtime({ tools: [] });
  t.after(() => runtime.close());
  const query = { workspaceRoot: root, workspaceHome: root };
  const { catalog, descriptor } = await runtime.resolveWorkspaceSkillCatalog(query);
  assert.equal(descriptor.schema, 'metask.skill-catalog/v1');
  assert.equal(descriptor.health, 'healthy');
  assert.equal(descriptor.skills.length, 2);
  const invocation = (menu, name) => ({
    skillId: menu.skills.find((skill) => skill.invocation_name === name).skill_id,
    catalogRevision: menu.catalog_revision,
    argumentsJson: JSON.stringify({ values: ['main.zig'] }),
  });
  const review = invocation(descriptor, 'review');
  const deploy = invocation(descriptor, 'deploy');
  const policy = { grantedSkillIds: [review.skillId], grantedSkillStates: ['user_invocable_only'] };
  const options = { apiKey: 'test-key', baseUrl: provider.baseUrl, workspace: root, workspaceHome: root };
  assert.throws(() => runtime.session('mock-model', { ...options, skillCatalog: catalog }), coreError('INVALID_ARGUMENT'));
  assert.throws(() => runtime.session('mock-model', { ...options, skillPolicy: policy }), coreError('INVALID_ARGUMENT'));
  const session = runtime.session('mock-model', { ...options, skillCatalog: catalog, skillPolicy: policy });
  runtime.releaseSkillCatalog(catalog);
  assert.throws(() => runtime.releaseSkillCatalog(catalog), coreError('INVALID_STATE'));
  assert.throws(() => session.bindSkillPolicy(policy, catalog), coreError('INVALID_STATE'));
  await assert.rejects(session.runSkill(deploy, { runId: 7n }), coreError('SKILL_POLICY_VIOLATION'));
  await assert.rejects(session.runSkill({ ...review, argumentsJson: '{' }, { runId: 7n }), coreError('INVALID_SKILL_ARGUMENTS'));
  assert.equal(provider.requests.length, 0);
  const first = await session.runSkill(review, {
    runId: 7n, contextBlocks: [{ label: 'branch', text: 'feature-17' }], requestGate: () => true,
  });
  assert.equal(first.runId, 7n);
  assert.equal(first.text, 'reviewed');
  const request = JSON.stringify(provider.requests[0].messages);
  assert.match(request, /FIRST_REVIEW main\.zig/);
  assert.match(request, /feature-17/);
  assert.doesNotMatch(request, /NEVER_DEPLOY/);
  assert.ok(!provider.requests[0].tools?.some((tool) => tool.name === 'Skill'));
  session.bindSkillPolicy({ ...policy, grantedSkillStates: ['off'] });
  await assert.rejects(session.runSkill(review, { runId: 8n }), coreError('SKILL_POLICY_VIOLATION'));
  session.bindSkillPolicy({ grantedSkillIds: [review.skillId] });
  writeSkill(root, 'review', 'SECOND_REVIEW');
  const next = await runtime.resolveWorkspaceSkillCatalog(query);
  const updated = invocation(next.descriptor, 'review');
  assert.notEqual(review.catalogRevision, updated.catalogRevision);
  assert.notEqual(review.skillId, updated.skillId);
  assert.throws(() => session.bindSkillPolicy(policy, next.catalog), coreError('INVALID_ARGUMENT'));
  await assert.rejects(session.runSkill(updated, { runId: 8n }), coreError('STALE_CATALOG'));
  assert.equal(provider.requests.length, 1);
  const skillPolicy = { grantedSkillIds: [updated.skillId], grantedSkillStates: ['name_only'] };
  session.bindSkillPolicy(skillPolicy, next.catalog);
  runtime.releaseSkillCatalog(next.catalog);
  assert.equal((await session.runSkill(updated, { runId: 8n })).text, 'updated');
  assert.match(JSON.stringify(provider.requests[1].messages.at(-1)), /SECOND_REVIEW main\.zig/);
  const listing = provider.requests[1].tools.find((tool) => tool.name === 'Skill').description;
  assert.match(listing, /review/);
  assert.doesNotMatch(listing, /Test review/);
  const checkpoint = session.exportCheckpoint().data;
  session.close();
  const restoredCatalog = await runtime.resolveWorkspaceSkillCatalog(query);
  const restored = runtime.restoreSession({
    ...options, checkpoint, skillCatalog: restoredCatalog.catalog, skillPolicy: { ...skillPolicy, grantedSkillStates: ['off'] },
  });
  runtime.releaseSkillCatalog(restoredCatalog.catalog);
  assert.equal(restored.restoreReport.skill.disposition, 'narrowed');
  await assert.rejects(restored.runSkill(updated), coreError('SKILL_POLICY_VIOLATION'));
  restored.bindSkillPolicy({ ...skillPolicy, grantedSkillStates: ['on'] });
  assert.equal((await restored.runSkill(updated)).text, 'restored');
  assert.match(JSON.stringify(provider.requests[2].messages.at(-1)), /SECOND_REVIEW main\.zig/);
  assert.match(provider.requests[2].tools.find((tool) => tool.name === 'Skill').description, /Test review/);
});

test('catalog queries carry source priorities, namespace and epoch and keep the Runtime busy', { skip }, async (t) => {
  const root = workspace(t);
  const home = workspace(t);
  writeSkill(root, 'review', 'WORKSPACE');
  writeSkill(home, 'notes', 'HOME');
  writeSkill(root, 'review', 'EXTRA', '.extra');
  writeSkill(home, 'notes', 'LOWER_PRIORITY', '.extra');
  writeSkill(home, 'notes', 'NAMESPACED', '.more');
  const runtime = new metacodes.Runtime({ tools: [] });
  t.after(() => runtime.close());
  const source = { scope: 'workspace', root: path.join(root, '.extra', 'skills'), sourceInstanceId: 'extra', priority: -1 };
  const query = {
    workspaceRoot: root, workspaceHome: home, workspaceEpoch: 'one',
    defaultUserSourcePriority: 2147483647, defaultWorkspaceSourcePriority: -2147483648,
    additionalSources: [source, {
      scope: 'user', root: path.join(home, '.extra', 'skills'), sourceInstanceId: 'extra.home', priority: 1,
    }, {
      scope: 'user', root: path.join(home, '.more', 'skills'), sourceInstanceId: 'more', skillNamespace: 'plugin',
    }],
  };
  const pending = runtime.resolveWorkspaceSkillCatalog(query);
  assert.throws(() => runtime.close(), { code: 'BUSY' });
  const { catalog, descriptor } = await pending;
  const entry = (name) => descriptor.skills.find((skill) => skill.invocation_name === name);
  assert.equal(entry('review').source.source_instance_id, 'extra');
  assert.equal(entry('plugin:notes').source.source_scope, 'user');
  assert.equal(entry('notes').source.source_instance_id, 'agents.user.default');
  const second = await runtime.resolveWorkspaceSkillCatalog({ ...query, workspaceEpoch: 'two' });
  assert.notEqual(second.descriptor.catalog_revision, descriptor.catalog_revision);
  await assert.rejects(runtime.resolveWorkspaceSkillCatalog({
    ...query, additionalSources: [{ ...source, skillNamespace: 'bad:name' }],
  }), coreError('INVALID_ARGUMENT'));
  await assert.rejects(runtime.resolveWorkspaceSkillCatalog({ ...query, workspaceRoot: 42 }), TypeError);
  await assert.rejects(runtime.resolveWorkspaceSkillCatalog({ ...query, defaultUserSourcePriority: 2147483648 }), RangeError);
  assert.throws(() => runtime.releaseSkillCatalog({}), TypeError);
  const other = new metacodes.Runtime({ tools: [] });
  t.after(() => other.close());
  assert.throws(() => other.releaseSkillCatalog(catalog), TypeError);
  runtime.close();
  assert.throws(() => other.releaseSkillCatalog(catalog), coreError('INVALID_STATE'));
  assert.throws(() => other.releaseSkillCatalog(second.catalog), coreError('INVALID_STATE'));
});

test('a Skill policy needs one state per grant and can deny all Skills', { skip }, async (t) => {
  const root = workspace(t);
  const provider = await withProvider(t, [['text', 'allowed']]);
  writeSkill(root, 'notes', 'NOTES');
  const { runtime, session } = open(t, { tools: [] }, provider, root, { workspaceHome: root });
  const { catalog, descriptor } = await runtime.resolveWorkspaceSkillCatalog({ workspaceRoot: root, workspaceHome: root });
  const input = { skillId: descriptor.skills[0].skill_id, catalogRevision: descriptor.catalog_revision };
  const policy = { grantedSkillIds: [input.skillId] };
  assert.throws(() => session.bindSkillPolicy(policy), coreError('INVALID_STATE'));
  assert.throws(() => session.bindSkillPolicy({ ...policy, grantedSkillStates: [] }, catalog), TypeError);
  assert.throws(() => session.bindSkillPolicy({ grantedSkillIds: [null] }, catalog), TypeError);
  assert.throws(() => session.bindSkillPolicy({ ...policy, grantedSkillStates: [0] }, catalog), TypeError);
  assert.throws(() => session.bindSkillPolicy(policy, {}), TypeError);
  await assert.rejects(session.runSkill({ ...input, argumentsJson: [] }), TypeError);
  await assert.rejects(session.runSkill(input, null), TypeError);
  session.bindSkillPolicy({ grantedSkillIds: [] }, catalog);
  runtime.releaseSkillCatalog(catalog);
  await assert.rejects(session.runSkill(input), coreError('SKILL_POLICY_VIOLATION'));
  session.bindSkillPolicy(policy);
  assert.equal((await session.runSkill(input)).text, 'allowed');
  assert.equal(provider.requests.length, 1);
});

test('Goal continuations charge usage, preserve exact budgets and resume after a checkpoint', { skip }, async (t) => {
  const provider = await withProvider(t, [['text', 'first step'], ['text', 'second step']]);
  const root = workspace(t);
  const { runtime, session } = open(t, { tools: [] }, provider, root);
  assert.deepEqual(session.getGoal(), { goal: null });
  await assert.rejects(session.continueGoal('continue'), TypeError);
  await assert.rejects(session.continueGoal({ runId: 41n }), coreError('GOAL_CONFLICT'));
  assert.throws(() => session.updateGoal({ objective: 'missing' }), coreError('GOAL_CONFLICT'));
  const budget = 9007199254740993n;
  session.setGoal({ objective: '  Ship <v1>  ', tokenBudget: budget });
  const initial = session.getGoal().goal;
  assert.equal(initial.status, 'active');
  assert.equal(initial.objective, 'Ship <v1>');
  assert.equal(initial.token_budget, Number(budget));
  assert.equal(initial.tokens_used, 0);
  const events = [];
  const running = session.continueGoal({
    runId: 41n, contextBlocks: [{ label: 'plan', text: 'PLAN_MARKER' }], onEvent: (event) => events.push(event),
  });
  assert.throws(() => session.getGoal(), coreError('BUSY'));
  assert.throws(() => session.setGoal({ objective: 'replace' }), coreError('BUSY'));
  assert.throws(() => session.updateGoal({ action: 'pause' }), coreError('BUSY'));
  assert.throws(() => session.clearGoal(), coreError('BUSY'));
  assert.throws(() => session.bindSkillPolicy({ grantedSkillIds: [] }), coreError('BUSY'));
  const result = await running;
  assert.equal(result.text, 'first step');
  assert.equal(result.runId, 41n);
  const request = JSON.stringify(provider.requests[0].messages);
  assert.match(request, /Ship &lt;v1&gt;/);
  assert.match(request, /PLAN_MARKER/);
  assert.ok(request.includes(String(budget)));
  const charged = session.getGoal().goal;
  assert.equal(charged.id, initial.id);
  assert.equal(charged.tokens_used, result.usage.input_tokens + result.usage.output_tokens);
  assert.ok(charged.tokens_used > 0);
  assert.deepEqual(events.filter((event) => event.goal_updated).at(-1).goal_updated, charged);
  session.updateGoal({ objective: 'Ship v2', tokenBudget: 500n, action: 'pause' });
  const paused = session.getGoal().goal;
  assert.equal(paused.objective, 'Ship v2');
  assert.equal(paused.token_budget, 500);
  assert.equal(paused.status, 'paused');
  assert.equal(paused.tokens_used, charged.tokens_used);
  await assert.rejects(session.continueGoal({ runId: 42n }), coreError('GOAL_CONFLICT'));
  assert.equal(provider.requests.length, 1);
  const checkpoint = session.exportCheckpoint().data;
  session.close();
  const restored = runtime.restoreSession({ checkpoint, apiKey: 'test-key', baseUrl: provider.baseUrl, workspace: root });
  assert.deepEqual(restored.getGoal().goal, paused);
  assert.throws(() => restored.updateGoal({ objective: 'discard', tokenBudget: 1n, action: 'activate' }),
    coreError('GOAL_CONFLICT'));
  assert.deepEqual(restored.getGoal().goal, paused);
  restored.updateGoal({ tokenBudget: budget + 2n, action: 'activate' });
  assert.equal(restored.getGoal().goal.status, 'active');
  assert.equal((await restored.continueGoal({ runId: 42n, constraints: {} })).text, 'second step');
  const next = JSON.stringify(provider.requests[1].messages.at(-1));
  assert.match(next, /Ship v2/);
  assert.ok(next.includes(String(budget + 2n)));
  assert.ok(restored.getGoal().goal.tokens_used > charged.tokens_used);
  restored.updateGoal({ tokenBudget: 0n, action: 'block' });
  assert.equal(restored.getGoal().goal.token_budget, null);
  assert.equal(restored.getGoal().goal.status, 'blocked');
  restored.updateGoal({ action: 'complete' });
  assert.equal(restored.getGoal().goal.status, 'complete');
  restored.clearGoal();
  assert.deepEqual(restored.getGoal(), { goal: null });
  restored.clearGoal();
  await assert.rejects(restored.continueGoal(), coreError('GOAL_CONFLICT'));
  assert.equal(provider.requests.length, 2);
});

test('Goal input types and field presence preserve ownership of usage and status', { skip }, async (t) => {
  const provider = await withProvider(t, []);
  const { session } = open(t, { tools: [] }, provider, workspace(t));
  assert.throws(() => session.setGoal({ objective: null }), TypeError);
  assert.throws(() => session.setGoal({ objective: 'test', tokenBudget: 10 }), TypeError);
  assert.throws(() => session.setGoal({ objective: 'test', tokenBudget: -1n }), RangeError);
  assert.throws(() => session.setGoal({ objective: '   ' }), coreError('INVALID_ARGUMENT'));
  session.setGoal({ objective: 'test' });
  const original = session.getGoal();
  assert.equal(original.goal.token_budget, null);
  assert.throws(() => session.updateGoal({}), coreError('INVALID_ARGUMENT'));
  assert.throws(() => session.updateGoal({ objective: '' }), coreError('INVALID_ARGUMENT'));
  assert.throws(() => session.updateGoal({ tokenBudget: 2n ** 64n }), RangeError);
  for (const request of [null, [], { tokenBudget: 0 }, { action: 1 }, { tokensUsed: 10n }, { status: 'paused' },
    { objective: 'changed', tokens_used: 1 }, { timeUsedMs: 0n }]) {
    assert.throws(() => session.updateGoal(request), TypeError);
  }
  assert.deepEqual(session.getGoal(), original);
  session.setGoal({ objective: 'replacement', tokenBudget: 100n });
  assert.notEqual(session.getGoal().goal.id, original.goal.id);
  assert.equal(session.getGoal().goal.tokens_used, 0);
});

test('a text run returns the final answer, events and usage', { skip }, async (t) => {
  const provider = await withProvider(t, [['text', 'hello from the mock']]);
  const { session } = open(t, { tools: [] }, provider, workspace(t));
  const tags = [];
  const result = await session.run('say hello', { onEvent: (event) => tags.push(Object.keys(event)[0]) });
  assert.equal(result.text, 'hello from the mock');
  assert.equal(result.stopReason, 'end_turn');
  assert.equal(result.turns, 1);
  assert.equal(result.usage.input_tokens, 11);
  assert.ok(tags.includes('text_chunk'));
  assert.ok(tags.includes('output_segment_end'));
  assert.match(JSON.stringify(provider.requests[0].messages), /say hello/);
});

test('request overrides a Messages route cannot carry are named once, before the request', { skip }, async (t) => {
  const provider = await withProvider(t, [['text', 'one'], ['text', 'two']]);
  const { session } = open(t, { tools: [] }, provider, workspace(t));
  session.setRunPolicy({ request_overrides: { temperature: 0.5, response_format: 'json_object' } });
  const events = [];
  const first = await session.run('first', { onEvent: (event) => events.push(event) });
  await session.run('second', { onEvent: (event) => events.push(event) });
  const unsent = events.filter((event) => 'request_overrides_unsent' in event).map((event) => event.request_overrides_unsent);
  assert.deepEqual(unsent, [{
    fields: ['temperature', 'response_format'],
    protocol: 'anthropic_messages',
    message: 'Not sent on Anthropic Messages: temperature, response_format.',
  }]);
  assert.equal(first.text, 'one');
  assert.equal(provider.requests.length, 2);
  for (const request of provider.requests) {
    assert.equal('temperature' in request, false);
    assert.equal('response_format' in request, false);
  }
});

test('an event tag this package does not know reaches listeners and changes nothing', { skip }, async (t) => {
  const provider = await withProvider(t, [['text', 'after']]);
  const seen = [];
  const { session } = open(t, { tools: [] }, provider, workspace(t), { onEvent: (event) => seen.push(event) });
  session._event(JSON.stringify({ future_event: { answer: 42 } }), false);
  const result = await session.run('go');
  assert.deepEqual(seen[0], { future_event: { answer: 42 } });
  assert.equal(result.text, 'after');
  assert.equal(result.stopReason, 'end_turn');
});

test('the Host selects a new session id', { skip }, async (t) => {
  const newSessionId = '1234567890abcdef12345678';
  const provider = await withProvider(t, [['text', 'selected']]);
  const root = workspace(t);
  const { runtime, session } = open(t, { tools: [] }, provider, root, { newSessionId });
  const options = { baseUrl: provider.baseUrl, apiKey: 'test-key', workspace: root, newSessionId };
  assert.equal(session.describe().session_id, newSessionId);
  assert.throws(() => runtime.session('mock-model', options), { code: 'LOGICAL_SESSION_CONFLICT' });
  assert.equal((await session.run('hello')).text, 'selected');
  session.close();
  assert.equal(runtime.session('mock-model', options).describe().session_id, newSessionId);
  assert.throws(() => runtime.session('mock-model', { ...options, newSessionId: '../../etc' }), { code: 'INVALID_ARGUMENT' });
});

test('host model limits reach describe, the request and set_model', { skip }, async (t) => {
  const provider = await withProvider(t, [['text', 'one'], ['text', 'two']]);
  const root = workspace(t);
  const { runtime, session } = open(t, { tools: [] }, provider, root, {
    modelCapabilities: [
      { model: 'MOCK-MODEL', maxInputTokens: 300000, maxTokens: 52000 },
      { model: 'other', imageInput: true },
    ],
  });
  const options = { baseUrl: provider.baseUrl, apiKey: 'test-key', workspace: root };
  for (const fields of [{}, { maxTokens: 2 ** 32 }, { maxInputTokens: -1 }, { maxTokens: 0.5 }, { imageInput: 1 }]) {
    assert.throws(() => runtime.session('mock-model', { ...options, modelCapabilities: [{ model: 'other', ...fields }] }));
  }
  assert.throws(
    () => runtime.session('mock-model', { ...options, modelCapabilities: [{ model: 'm', imageInput: true }, { model: 'M', maxTokens: 5 }] }),
    { code: 'INVALID_ARGUMENT' },
  );
  let described = session.describe();
  assert.equal(described.context.window_tokens, 300000);
  assert.equal(described.context.manual_compact_threshold, 150000);
  assert.equal(described.max_input_tokens, 300000);
  assert.equal(described.max_tokens, 52000);
  assert.equal((await session.run('one')).text, 'one');
  assert.equal(provider.requests[0].max_tokens, 52000);
  session.setModel('other');
  described = session.describe();
  assert.equal(described.context.window_tokens, 200000);
  assert.deepEqual(described.image_input, { supported: true, source: 'host' });
  assert.equal((await session.run('two')).text, 'two');
  assert.equal(provider.requests[1].max_tokens, 32000);
});

test('a model failure reaches the result and a later success clears it', { skip }, async (t) => {
  const provider = await withProvider(t, [
    ['status', 402, { 'x-request-id': 'req-node-1' }, { error: { code: 'insufficient_balance', message: 'Balance too low' } }],
    ['text', 'fine now'],
  ]);
  const { session } = open(t, { tools: [] }, provider, workspace(t));
  const tags = [];
  const failed = await session.run('fails', { onEvent: (event) => tags.push(Object.keys(event)[0]) });
  assert.equal(failed.stopReason, 'api_error');
  assert.equal(failed.modelError.category, 'payment_required');
  assert.equal(failed.modelError.code, 'insufficient_balance');
  assert.equal(failed.modelError.message, 'Balance too low');
  assert.equal(failed.modelError.http_status, 402);
  assert.equal(failed.modelError.request_id, 'req-node-1');
  assert.equal(failed.modelError.retry, 'not_retryable');
  assert.equal(tags.filter((tag) => tag === 'model_error').length, 1);
  assert.equal(tags[tags.length - 1], 'run_state');
  const recovered = await session.run('succeeds');
  assert.equal(recovered.stopReason, 'end_turn');
  assert.equal(recovered.modelError, null);
});

test('a message too large for the window is left out with zero attempts', { skip }, async (t) => {
  const provider = await withProvider(t, [['text', 'small answer']]);
  const { session } = open(t, { tools: [] }, provider, workspace(t));
  const leftOut = await session.run('h'.repeat(1024 * 1024));
  assert.equal(leftOut.stopReason, 'api_error');
  assert.equal(leftOut.modelError.category, 'context_window');
  assert.equal(leftOut.modelError.code, 'message_exceeds_context_window');
  assert.equal(leftOut.modelError.attempts, 0);
  assert.equal(leftOut.modelError.http_status, null);
  assert.equal(leftOut.modelError.retry, 'not_retryable');
  assert.match(leftOut.modelError.message, /K tokens/);
  const answered = await session.run('small');
  assert.equal(answered.stopReason, 'end_turn');
  assert.equal(provider.requests.length, 1);
});

const RESTART_AFTER_STREAM_CUT =
  'Your previous response was cut off mid-stream and none of it was kept. Answer ag' +
  'ain from the start and get to the point: reason briefly, then give the response or make a tool call.';

function withRestartRequest(request) {
  const expected = structuredClone(request);
  expected.messages.at(-1).content.push({ type: 'text', text: RESTART_AFTER_STREAM_CUT });
  return expected;
}

test('a stream cut after thinking is sent again under the budget (Revision 28)', { skip }, async (t) => {
  // Issue #452: thinking, then the body ends with no stop reason.
  const provider = await withProvider(t, [['thinking_cut', 'private reasoning'], ['text', 'recovered']]);
  const { session } = open(t, { tools: [] }, provider, workspace(t));
  const events = [];
  const result = await session.run('think', { streamRetryBudget: 1, onEvent: (event) => events.push(event) });
  assert.equal(result.stopReason, 'end_turn');
  assert.equal(result.text, 'recovered');
  assert.equal(result.modelError, null);
  assert.equal(provider.requests.length, 2);
  assert.deepEqual(provider.requests[1], withRestartRequest(provider.requests[0]));
  const payloads = (tag) => events.filter((event) => tag in event).map((event) => event[tag]);
  assert.deepEqual(payloads('thinking_discarded'), [{ index: 0, turn: 1, group: 0, bytes: 17 }]);
  // One failed stream of at most three: the first attempt, the request's own
  // re-issue (#461) and the budget's one, after the short backoff.
  const rn1 = payloads('retry_notice');
  assert.equal(rn1.length, 1);
  assert.equal(rn1[0].attempt, 1);
  assert.equal(rn1[0].next_attempt, 2);
  assert.equal(rn1[0].max, 3);
  assert.equal(rn1[0].delay_ms, 1000);
  assert.equal(rn1[0].retracted_visible_output, true);
  assert.equal(rn1[0].reason, 'stream_interrupted');
  assert.equal(typeof rn1[0].outage_elapsed_ms, 'number');
  assert.deepEqual(result.segments.map((segment) => segment.disposition), ['discarded', 'final']);
});

test('without a budget a request cut twice after thinking ends the Run', { skip }, async (t) => {
  // Issue #461: every request has one re-issue of its own; the second cut of
  // the same request ends the Run.
  const provider = await withProvider(t, [
    ['thinking_cut', 'private reasoning'],
    ['thinking_cut', 'private reasoning'],
    ['text', 'never sent'],
  ]);
  const { session } = open(t, { tools: [] }, provider, workspace(t));
  const events = [];
  const result = await session.run('think', { onEvent: (event) => events.push(event) });
  assert.equal(result.stopReason, 'api_error');
  assert.equal(provider.requests.length, 2);
  assert.deepEqual(provider.requests[1], withRestartRequest(provider.requests[0]));
  const payloads = (tag) => events.filter((event) => tag in event).map((event) => event[tag]);
  assert.deepEqual(payloads('thinking_discarded'), [{ index: 0, turn: 1, group: 0, bytes: 17 }]);
  const rn2 = payloads('retry_notice');
  assert.equal(rn2.length, 1);
  assert.equal(rn2[0].attempt, 1);
  assert.equal(rn2[0].next_attempt, 2);
  assert.equal(rn2[0].max, 2);
  assert.equal(rn2[0].delay_ms, 1000);
  assert.equal(rn2[0].retracted_visible_output, true);
  assert.equal(rn2[0].reason, 'stream_interrupted');
  assert.equal(result.modelError.attempts, 2);
  assert.equal(typeof result.modelError.synthetic_message, 'boolean');
  assert.equal(typeof result.modelError.elapsed_ms, 'number');
  await assert.rejects(session.run('think', { streamRetryBudget: 9 }), RangeError);
  assert.equal(provider.requests.length, 2);
});

test('every event of a Run arrives before its Promise settles', { skip }, async (t) => {
  const provider = await withProvider(t, [['text', 'ordered']]);
  const { session } = open(t, { tools: [] }, provider, workspace(t));
  const tags = [];
  await session.run('go', { onEvent: (event) => tags.push(Object.keys(event)[0]) });
  const last = tags.at(-1);
  assert.equal(last, 'run_state');
});

test('an async JavaScript tool result reaches the model', { skip }, async (t) => {
  const calls = [];
  const add = metacodes.tool({
    name: 'add',
    description: 'Add two integers.',
    inputSchema: { type: 'object', properties: { a: { type: 'integer' }, b: { type: 'integer' } }, required: ['a', 'b'] },
    handler: async ({ a, b }) => {
      calls.push([a, b]);
      await new Promise((resolve) => setTimeout(resolve, 10));
      return String(a + b);
    },
  });
  const provider = await withProvider(t, [['tool', 'add', { a: 2, b: 3 }], ['echo']]);
  const { session } = open(t, { tools: [], hostTools: [add] }, provider, workspace(t), { permissionMode: 'full_access' });
  const result = await session.run('add 2 and 3');
  assert.deepEqual(calls, [[2, 3]]);
  assert.equal(result.text, 'saw: 5');
  assert.equal(result.toolCalls, 1);
  assert.ok(provider.requests[0].tools.some((advertised) => advertised.name === 'add'));
});

test('a throwing tool becomes a model-visible error', { skip }, async (t) => {
  const broken = metacodes.tool({ name: 'broken', handler: () => { throw new Error('disk on fire'); } });
  const provider = await withProvider(t, [['tool', 'broken', {}], ['echo']]);
  const { session } = open(t, { tools: [], hostTools: [broken] }, provider, workspace(t), { permissionMode: 'full_access' });
  const result = await session.run('try it');
  assert.match(result.text, /disk on fire/);
  assert.equal(result.stopReason, 'end_turn');
});

test('a ToolError reaches the model word for word', { skip }, async (t) => {
  const { ToolError } = metacodes;
  const receipt = JSON.stringify({ code: 'stale-version', retry: false });
  const thrown = [new Error(receipt), new ToolError(receipt), Object.assign(new ToolError('x'), { message: 7 })];
  const provider = await withProvider(t, [...thrown.map(() => ['tool', 'broken', {}]), ['text', 'done']]);
  const broken = metacodes.tool({ name: 'broken', handler: async () => { throw thrown.shift(); } });
  const { session } = open(t, { tools: [], hostTools: [broken] }, provider, workspace(t), { permissionMode: 'full_access' });
  await session.run('try it');
  const results = toolResults(provider.requests.at(-1));
  assert.deepEqual(results.map((result) => result.is_error), [true, true, true]);
  assert.deepEqual(results.map((result) => JSON.parse(result.content).error.detail), [`Error: ${receipt}`, receipt, 'ToolError: 7']);
});

test('the built-in Read tool reads the workspace', { skip }, async (t) => {
  const root = workspace(t);
  fs.writeFileSync(path.join(root, 'notes.txt'), 'the secret is 42\n');
  const provider = await withProvider(t, [['tool', 'Read', { file_path: 'notes.txt' }], ['echo']]);
  const { session } = open(t, { tools: ['Read'] }, provider, root);
  const result = await session.run('read notes.txt');
  assert.match(result.text, /the secret is 42/);
});

test('the built-in Grep and Glob tools search the workspace', { skip }, async (t) => {
  const root = workspace(t);
  fs.writeFileSync(path.join(root, 'notes.txt'), 'the secret is 42\n');
  const searches = [
    ['Grep', { pattern: 'secret', output_mode: 'content' }, /the secret is 42/],
    ['Glob', { pattern: '*.txt' }, /notes\.txt/],
  ];
  for (const [name, args, expected] of searches) {
    const provider = await withProvider(t, [['tool', name, args], ['echo']]);
    const { session } = open(t, { tools: [name] }, provider, root);
    const result = await session.run('find the secret');
    assert.match(result.text, expected);
  }
});

test('Grep and Glob use the ripgrep beside the library before PATH', {
  skip: skip || (process.platform === 'win32' ? 'the decoy rg is a shell script' : false),
}, (t) => {
  const root = workspace(t);
  const decoy = path.join(root, 'decoy-bin');
  fs.mkdirSync(decoy);
  fs.writeFileSync(path.join(decoy, 'rg'), '#!/bin/sh\necho decoy-rg\n', { mode: 0o755 });
  const env = { ...process.env, PATH: `${decoy}${path.delimiter}${process.env.PATH ?? ''}` };
  delete env.RG_BIN;
  delete env.NODE_TEST_CONTEXT;
  const child = spawnSync(process.execPath, [
    '--test', '--test-reporter=tap', '--test-name-pattern', '^the built-in Grep and Glob tools search the workspace$', __filename,
  ], { env, encoding: 'utf8', timeout: 120000 });
  assert.equal(child.status, 0, child.stdout + child.stderr);
  assert.match(child.stdout, /# pass 1\b/);
});

test('the session, workspace, KG and cron builtins reach the provider tool surface', { skip }, async (t) => {
  const tools = [
    'ReadArtifact', 'KgRemember', 'KgRecall', 'KgContext', 'ApplyPatch', 'NotebookEdit', 'Monitor',
    'CodeMap', 'FindSymbol', 'TaskOutput', 'CronCreate', 'CronDelete', 'CronList', 'ScheduleWakeup',
    'FormalAuditTask', 'PushNotification',
  ];
  const provider = await withProvider(t, [['text', 'ready'], ['text', 'ready']]);
  const root = workspace(t);
  const { runtime, session } = open(t, { tools }, provider, root, { shell: 'unrestricted' });
  await session.run('inspect tools');
  assert.deepEqual(provider.requests[0].tools.map((tool) => tool.name).sort(), [...tools].sort());
  const disabled = runtime.session('mock-model', { baseUrl: provider.baseUrl, apiKey: 'test-key', workspace: root });
  await disabled.run('inspect tools');
  assert.deepEqual(provider.requests[1].tools.map((tool) => tool.name).sort(), tools.filter((name) => name !== 'Monitor').sort());
  assert.throws(() => new metacodes.Runtime({ tools: ['UnknownBuiltin'] }), /unknown built-in tools/);
});

test('MCP resource and worktree builtins reach the provider tool surface', { skip }, async (t) => {
  const provider = await withProvider(t, [['text', 'ready']]);
  const tools = ['ListMcpResourcesTool', 'ReadMcpResourceTool', 'EnterWorktree', 'ExitWorktree'];
  const { runtime, session } = open(t, { tools }, provider, workspace(t));
  assert.throws(() => runtime.connectConfigured({}), { code: 'INVALID_ARGUMENT' });
  assert.equal(session.setRunPolicy({}).configured_mcp, false);
  assert.throws(() => session.setRunPolicy({ configured_mcp: true }), { code: 'INVALID_ARGUMENT' });
  const result = await session.run('inspect the available tools');
  assert.equal(result.text, 'ready');
  assert.deepEqual(provider.requests[0].tools.map((tool) => tool.name).sort(), [...tools, 'ReadArtifact'].sort());
});

test('updatePermissionRules synchronously rejects null, arrays and strings with TypeError', { skip }, async (t) => {
  const provider = await withProvider(t, []);
  const { session } = open(t, { tools: [] }, provider, workspace(t));
  for (const rules of [null, [], 'Write']) {
    assert.throws(() => session.updatePermissionRules(rules), TypeError, JSON.stringify(rules));
  }
});

test('permission rules replace the policy between Runs and cannot change mid-Run', { skip }, async (t) => {
  const root = workspace(t);
  const target = path.join(root, 'note.txt');
  const write = ['tool', 'Write', { file_path: target, content: 'written' }];
  const provider = await withProvider(t, [write, ['echo'], write, ['echo'], write, ['echo']]);
  let asked = 0;
  const { session } = open(t, { tools: ['Write'] }, provider, root, {
    onUiRequest(request) {
      asked++;
      assert.throws(() => session.updatePermissionRules({ deny: ['Write'] }), { name: 'AgentCoreError', code: 'BUSY' });
      return request.allowSession();
    },
  });
  await session.run('write the note');
  assert.equal(asked, 1);
  assert.equal(fs.readFileSync(target, 'utf8'), 'written');
  fs.unlinkSync(target);
  session.updatePermissionRules({ deny: ['Write'] });
  assert.throws(() => session.updatePermissionRules({ allow: ['Write('] }), { name: 'AgentCoreError', code: 'INVALID_ARGUMENT' });
  const denied = await session.run('write it again');
  assert.match(denied.text, /denied|permission|not allowed/i);
  assert.equal(asked, 1);
  assert.equal(fs.existsSync(target), false);
  session.updatePermissionRules({});
  await session.run('try again');
  assert.equal(asked, 2);
  assert.equal(fs.readFileSync(target, 'utf8'), 'written');
});

test('a permission request reaches the handler and a deny holds', { skip }, async (t) => {
  const root = workspace(t);
  const target = path.join(root, 'out.txt');
  const requests = [];
  const provider = await withProvider(t, [['tool', 'Write', { file_path: target, content: 'x' }], ['echo']]);
  const { session } = open(t, { tools: ['Write'] }, provider, root, {
    onUiRequest: (request) => { requests.push(request); return request.denyOnce(); },
  });
  const result = await session.run('write a file');
  assert.equal(requests.length, 1);
  assert.equal(requests[0].kind, 'permission');
  assert.equal(requests[0].data.tool.name, 'Write');
  assert.equal(fs.existsSync(target), false);
  assert.equal(result.stopReason, 'end_turn');
});

test('a credential-to-file request from the real library carries its reason, and a plain Bash request does not', { skip }, async (t) => {
  const root = workspace(t);
  const target = path.join(root, 'pw.txt');
  const requests = [];
  const provider = await withProvider(t, [
    ['tool', 'Bash', { command: `security find-generic-password -s x -w > ${target}` }],
    ['tool', 'Bash', { command: 'rm -r none-dir' }],
    ['echo'],
  ]);
  const { session } = open(t, { tools: ['Bash'] }, provider, root, {
    shell: 'unrestricted',
    onUiRequest: (request) => { requests.push(request); return request.denyOnce(); },
  });
  await session.run('save the password, then remove a directory');
  assert.equal(requests.length, 2);
  assert.equal(requests[0].reason, 'credential_to_file');
  assert.equal(requests[0].data.hard_to_undo, true);
  assert.equal(requests[1].reason, undefined);
  assert.equal(fs.existsSync(target), false);
});

test('an MCP tool permission request from the real library names its server', { skip }, (t) => {
  const root = workspace(t);
  const home = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'metacodes-node-home-')));
  t.after(() => fs.rmSync(home, { recursive: true, force: true }));
  const mock = path.join(__dirname, 'mock_mcp_server.js');
  fs.writeFileSync(path.join(home, 'config.json'), JSON.stringify({ mcpServers: { plc: { command: process.execPath, args: [mock] } } }));
  const child = `
const metacodes = require(${JSON.stringify(path.join(__dirname, '..'))});
const { startMockProvider } = require(${JSON.stringify(path.join(__dirname, 'mock_provider.js'))});
(async () => {
  const root = ${JSON.stringify(root)};
  const provider = await startMockProvider([['tool', 'mcp__plc__echo', { message: 'hi' }], ['echo']]);
  const runtime = new metacodes.Runtime({});
  runtime.connectConfigured({ workspace_root: root, server: 'plc' });
  for (let i = 0; i < 200; i += 1) {
    if (runtime.describeMcp().configured.state !== 'connecting') break;
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  const requests = [];
  const session = runtime.session('mock-model', {
    baseUrl: provider.baseUrl, apiKey: 'test-key', workspace: root,
    onUiRequest: (request) => { requests.push({ tool: request.data.tool, server: request.toolServer }); return request.denyOnce(); },
  });
  session.setRunPolicy({ configured_mcp: true });
  await session.run('ping it');
  console.log(JSON.stringify(requests));
  await provider.close();
  runtime.close();
})().catch((error) => { console.error(error); process.exit(1); });
`;
  const run = spawnSync(process.execPath, ['-e', child], {
    env: { ...process.env, METACODES_HOME: home }, encoding: 'utf8', timeout: 120000,
  });
  assert.equal(run.status, 0, run.stderr);
  const requests = JSON.parse(run.stdout.trim().split('\n').pop());
  assert.equal(requests.length, 1);
  assert.equal(requests[0].tool.namespace, 'mcp');
  assert.equal(requests[0].tool.name, 'echo');
  assert.equal(requests[0].server, 'plc');
});

test('an async allow lets the write happen', { skip }, async (t) => {
  const root = workspace(t);
  const target = path.join(root, 'out.txt');
  const provider = await withProvider(t, [['tool', 'Write', { file_path: target, content: 'written' }], ['text', 'done']]);
  const { session } = open(t, { tools: ['Write'] }, provider, root, {
    onUiRequest: async (request) => request.allowOnce(),
  });
  const result = await session.run('write a file');
  assert.equal(fs.readFileSync(target, 'utf8'), 'written');
  assert.equal(result.text, 'done');
});

test('without a handler the write is not allowed', { skip }, async (t) => {
  const root = workspace(t);
  const target = path.join(root, 'out.txt');
  const provider = await withProvider(t, [['tool', 'Write', { file_path: target, content: 'x' }], ['text', 'ok']]);
  const { session } = open(t, { tools: ['Write'] }, provider, root);
  await session.run('write a file');
  assert.equal(fs.existsSync(target), false);
});

test('stream yields events and then the result', { skip }, async (t) => {
  const provider = await withProvider(t, [['text', 'streamed']]);
  const { session } = open(t, { tools: [] }, provider, workspace(t));
  const stream = session.stream('go');
  const tags = [];
  for await (const event of stream) tags.push(Object.keys(event)[0]);
  assert.ok(tags.includes('text_chunk'));
  assert.equal((await stream.result).text, 'streamed');
});

test('a throwing listener rejects the Run and the session survives', { skip }, async (t) => {
  const provider = await withProvider(t, [['text', 'answer'], ['text', 'answer']]);
  const { session } = open(t, { tools: [] }, provider, workspace(t));
  await assert.rejects(session.run('one', { onEvent: () => { throw new TypeError('listener bug'); } }), /listener bug/);
  const result = await session.run('two');
  assert.equal(result.text, 'answer');
});

test('idle observations stay on the Session when the next Run starts', { skip }, async (t) => {
  const provider = await withProvider(t, [['text', 'answer']]);
  const allEvents = [];
  const runEvents = [];
  const { session } = open(t, { tools: [] }, provider, workspace(t), {
    diagnosticEvents: true, extendedEvents: true, onEvent: (event) => allEvents.push(event),
  });
  session.setPermissionMode('accept_edits');
  const result = await session.run('one', { onEvent: (event) => runEvents.push(event) });
  assert.equal(result.text, 'answer');
  assert.equal(allEvents.filter((event) => event.config_changed).length, 1);
  assert.equal(runEvents.filter((event) => event.config_changed).length, 0);
  assert.ok(runEvents.some((event) => event.diag_turn_begin));
  assert.ok(runEvents.some((event) => Object.hasOwn(event, 'stream_begin')));
  session.setPermissionMode('accept_edits');
  session.pollEvents();
  await new Promise(setImmediate);
  assert.equal(allEvents.filter((event) => event.config_changed).length, 1);
});

test('idle inputs continue existing history without an extra user message', { skip }, async (t) => {
  const provider = await withProvider(t, [['text', 'answer']]);
  const { session } = open(t, { tools: [] }, provider, workspace(t));
  await assert.rejects(session.continueHistory(), (error) => error.code === 'INVALID_STATE' && /NothingToContinue/.test(error.diagnostic));
  session.appendInput('input-alpha');
  session.appendInput([{ kind: 'text', text: 'input-beta' }, { kind: 'text', text: 'input-gamma' }]);
  assert.equal(provider.requests.length, 0);
  const result = await session.continueHistory();
  assert.equal(result.text, 'answer');
  assert.equal(provider.requests.length, 1);
  assert.equal(session.describe().conversation.message_count, 3);
  assert.equal(result.inputAccepted, 0);
  assert.equal(result.inputAdopted, 0);
  const message = JSON.stringify(provider.requests[0].messages);
  assert.ok(message.indexOf('input-alpha') < message.indexOf('input-beta'));
  assert.ok(message.indexOf('input-beta') < message.indexOf('input-gamma'));
});

const PNG = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';
const lastUserBlocks = (request) => request.messages.findLast((message) => message.role === 'user').content;

test('run and stream send text and image parts in order as one user message', { skip }, async (t) => {
  const provider = await withProvider(t, [['text', 'one'], ['text', 'two']]);
  const { session } = open(t, { tools: [] }, provider, workspace(t), {
    modelCapabilities: [{ model: 'mock-model', imageInput: true }],
  });
  const parts = [
    { kind: 'text', text: 'before' },
    { kind: 'image', mediaType: 'image/png', data: PNG },
    { kind: 'text', text: 'after' },
  ];
  const running = session.run(parts);
  parts[0].text = 'changed';
  parts.length = 1;
  assert.equal((await running).text, 'one');
  const sent = lastUserBlocks(provider.requests[0]).slice(-3);
  assert.deepEqual(sent.map((block) => block.type), ['text', 'image', 'text']);
  assert.equal(sent[0].text, 'before');
  assert.deepEqual(sent[1].source, { type: 'base64', media_type: 'image/png', data: PNG });
  assert.equal(sent[2].text, 'after');
  assert.equal((await session.stream([{ kind: 'text', text: 'streamed' }]).result).text, 'two');
  assert.equal(lastUserBlocks(provider.requests[1]).at(-1).text, 'streamed');
});

test('a malformed or refused part ends the Run before any request and the session survives', { skip }, async (t) => {
  const provider = await withProvider(t, [['text', 'still works']]);
  const { session } = open(t, { tools: [] }, provider, workspace(t));
  for (const parts of [[], [undefined], [{ type: 'text', text: 'x' }], [{ kind: 'text' }], [{ kind: 'image', mediaType: 'image/png' }], new Array(1)]) {
    await assert.rejects(session.run(parts), TypeError);
  }
  await assert.rejects(session.run(Object.create(null)), TypeError);
  assert.throws(() => session.appendInput([{ kind: 'image', data: PNG }]), TypeError);
  await assert.rejects(session.run([{ kind: 'image', mediaType: 'image/png', data: PNG }]),
    (error) => error.code === 'IMAGE_INPUT_CAPABILITY_UNKNOWN');
  await assert.rejects(session.run([{ kind: 'image', mediaType: 'image/png', data: 'AAAA' }]),
    (error) => error.code === 'INVALID_ARGUMENT');
  assert.equal(provider.requests.length, 0);
  assert.equal((await session.run('hello')).text, 'still works');
});

test('context blocks lead the user message of the Run they are given to', { skip }, async (t) => {
  const provider = await withProvider(t, [['text', 'one'], ['text', 'two']]);
  const { session } = open(t, { tools: [] }, provider, workspace(t));
  await session.run('question', { contextBlocks: [{ label: 'page', text: 'first fact' }, { label: 'cursor', text: 'second fact' }] });
  const blocks = lastUserBlocks(provider.requests[0]).map((block) => block.text);
  const context = blocks.findIndex((text) => text.includes('# page\nfirst fact') && text.includes('# cursor\nsecond fact'));
  assert.ok(context >= 0 && context < blocks.lastIndexOf('question'));
  assert.ok(blocks[context].indexOf('first fact') < blocks[context].indexOf('second fact'));
  for (const contextBlocks of [{}, [null], [{ label: 'page' }], [{ label: 1, text: 'x' }]]) {
    await assert.rejects(session.run('x', { contextBlocks }), TypeError);
  }
  await assert.rejects(session.run('x', { contextBlocks: new Array(33).fill({ label: 'a', text: 'b' }) }), RangeError);
  await assert.rejects(session.run('x', { contextBlocks: [{ label: '!', text: 'b' }] }), (error) => error.code === 'INVALID_ARGUMENT');
  await assert.rejects(session.continueHistory({ contextBlocks: [{ label: 'a', text: 'b' }] }), (error) => error.code === 'INVALID_ARGUMENT');
  assert.equal(provider.requests.length, 1);
  await session.run('next');
  assert.ok(!JSON.stringify(lastUserBlocks(provider.requests[1])).includes('first fact'));
});

test('a prompt profile edits the system prompt of every Run', { skip }, async (t) => {
  const provider = await withProvider(t, [['text', 'one'], ['text', 'two'], ['text', 'three'], ['text', 'four']]);
  const root = workspace(t);
  const promptProfile = [
    { op: 'replace', id: 'metacodes:identity', text: 'You are the Paper assistant.' },
    { op: 'add', id: 'host:rules', order: 150, text: 'Work in {{workspace_root}} with {{model}}.', interpolate: true },
    { op: 'remove', id: 'metacodes:tone' },
  ];
  const { runtime, session } = open(t, { tools: [] }, provider, root, { promptProfile });
  const events = [];
  await session.run('hello', { onEvent: (event) => events.push(event) });
  const { system } = provider.requests[0];
  assert.match(system, /You are the Paper assistant\./);
  assert.ok(system.includes(`Work in ${root} with mock-model.`), system);
  const plain = runtime.session('mock-model', { baseUrl: provider.baseUrl, apiKey: 'test-key', workspace: root });
  await plain.run('hello');
  assert.doesNotMatch(provider.requests[1].system, /Paper assistant|Work in /);
  const ids = events.find((event) => event.prompt_manifest).prompt_manifest.sections.map((section) => section.id);
  assert.ok(ids.includes('host:rules') && !ids.includes('metacodes:tone'), ids.join());
  assert.deepEqual(session.describe().prompt.profile, [
    { ...promptProfile[0], order: 0, interpolate: false },
    promptProfile[1],
    { ...promptProfile[2], order: 0, text: '', interpolate: false },
  ]);

  session.setPromptProfile([{ op: 'add', id: 'host:rules', order: -5, text: 'Answer in French.' }]);
  await session.run('again');
  assert.match(provider.requests[2].system, /Answer in French\./);
  assert.doesNotMatch(provider.requests[2].system, /Paper assistant/);
  session.setPromptProfile(null);
  await session.run('and again');
  assert.equal(provider.requests[3].system, provider.requests[1].system);
  assert.deepEqual(session.describe().prompt.profile, []);
});

test('a refused prompt profile changes nothing', { skip }, async (t) => {
  const provider = await withProvider(t, [['tool', 'probe', {}], ['text', 'done']]);
  const kept = [{ op: 'add', id: 'host:kept', order: 1, text: 'kept', interpolate: false }];
  let busy;
  const probe = metacodes.tool({
    name: 'probe',
    handler: () => {
      try { session.setPromptProfile(null); } catch (error) { busy = error; }
      return 'ok';
    },
  });
  const { runtime, session } = open(t, { tools: [], hostTools: [probe] }, provider, workspace(t), {
    promptProfile: kept, permissionMode: 'bypassPermissions',
  });
  const add = { op: 'add', id: 'host:a', text: 'a' };
  const refusals = [
    ['add', TypeError], [{ sections: [] }, TypeError], [[null], TypeError], [['add'], TypeError],
    [[{ ...add, op: 'append' }], TypeError], [[{ ...add, op: undefined }], TypeError], [[{ ...add, op: 'toString' }], TypeError],
    [[{ ...add, id: 7 }], TypeError], [[{ ...add, text: null }], TypeError], [[{ ...add, order: 1.5 }], TypeError],
    [[{ ...add, interpolate: 1 }], TypeError], [[{ ...add, title: 'x' }], /no field title/],
    [[{ op: 'replace', id: 'metacodes:safety-policy', text: 'x' }], { code: 'INVALID_ARGUMENT' }],
    [[{ op: 'remove', id: 'metacodes:identity' }], { code: 'INVALID_ARGUMENT' }],
    [[add, add], { code: 'INVALID_ARGUMENT' }],
    [[{ ...add, text: '{{user}}', interpolate: true }], { code: 'INVALID_ARGUMENT' }],
    [[{ ...add, text: 'x'.repeat(64 * 1024 + 1) }], { code: 'RESOURCE_LIMIT' }],
  ];
  const sessions = runtime.sessions.size;
  for (const [profile, expected] of refusals) {
    assert.throws(() => session.setPromptProfile(profile), expected, JSON.stringify(profile).slice(0, 80));
    assert.throws(() => runtime.session('mock-model', { apiKey: 'test-key', promptProfile: profile }), expected);
  }
  assert.throws(() => session.setPromptProfile(undefined), TypeError);
  assert.equal(runtime.sessions.size, sessions);
  const run = session.run('call the probe');
  assert.throws(() => session.setPromptProfile(null), { code: 'BUSY' });
  assert.equal((await run).text, 'done');
  assert.equal(busy.code, 'BUSY');
  assert.deepEqual(session.describe().prompt.profile, kept);
  assert.match(provider.requests[1].system, /kept/);
});

test('a part that starts a Run while it is read does not lose that Run', { skip }, async (t) => {
  const provider = await withProvider(t, [['text', 'inner'], ['text', 'later']]);
  const { session } = open(t, { tools: [] }, provider, workspace(t));
  let inner;
  const part = { kind: 'text', get text() { inner = session.run('inner'); return 'outer'; } };
  await assert.rejects(session.run([part]), /already active/);
  assert.equal((await inner).text, 'inner');
  assert.equal((await session.run('later')).text, 'later');
});

test('a Run whose request exceeds the durable budget says how much it needed', { skip }, async (t) => {
  const provider = await withProvider(t, []);
  const { session } = open(t, { tools: [] }, provider, workspace(t), {
    modelCapabilities: [{ model: 'mock-model', maxInputTokens: 4_000_000_000, maxTokens: 1000 }],
  });
  for (let index = 0; index < 3; index += 1) session.appendInput('x'.repeat(5.5 * 1024 * 1024));
  const result = await session.run('go');
  assert.equal(result.stopReason, 'checkpoint_budget_exhausted');
  assert.equal(result.checkpointOutcome, 'budget_exhausted');
  assert.ok(result.requiredCheckpointBytes > 16n * 1024n * 1024n);
  assert.equal(provider.requests.length, 0);
});

test('a result names its Run and reports the checkpoint budget', { skip }, async (t) => {
  const provider = await withProvider(t, [['tool', 'which_run', {}], ['text', 'done'], ['text', 'again']]);
  let seen = 0n;
  const which = metacodes.tool({ name: 'which_run', handler: (args, context) => { seen = context.runId; return 'ok'; } });
  const { session } = open(t, { tools: [], hostTools: [which] }, provider, workspace(t), { permissionMode: 'full_access' });
  const first = await session.run('go');
  assert.equal(first.runId, 1n);
  assert.equal(first.runId, seen);
  assert.equal(first.checkpointOutcome, 'none');
  assert.equal(first.compactionRecommended, false);
  assert.equal(first.durableUsageBytes, BigInt(session.describe().budget.durable_usage_bytes));
  assert.ok(first.durableUsageBytes > 0n);
  assert.equal(first.requiredCheckpointBytes, 0n);
  const second = await session.run('go on');
  assert.equal(second.runId, 2n);
  assert.ok(second.durableUsageBytes > first.durableUsageBytes);
  const stopped = session.run('never sent');
  session.abort();
  const aborted = await stopped;
  assert.equal(aborted.runId, 3n);
  assert.deepEqual(
    [aborted.stopReason, aborted.checkpointOutcome, aborted.compactionRecommended, aborted.durableUsageBytes, aborted.requiredCheckpointBytes],
    ['aborted', 'none', false, 0n, 0n],
  );
});

test('pending input probes end the job wait normally and validate their result', { skip }, async (t) => {
  for (const invalid of [false, true]) {
    const provider = await withProvider(t, [
      ['tool', 'Bash', { command: 'sleep 30', run_in_background: true }], ['text', 'waiting'],
    ]);
    let calls = 0;
    const { session } = open(t, { tools: ['Bash'] }, provider, workspace(t), {
      permissionMode: 'full_access', shell: 'unrestricted',
      hasPendingInput: (run) => {
        calls += 1;
        assert.equal(run.runId, 1n);
        assert.match(run.sessionId, /^[0-9a-f]{24}$/);
        return invalid ? Promise.resolve(true) : true;
      },
    });
    session.setRunPolicy({ background_job_notifications: true });
    if (invalid) {
      await assert.rejects(session.run('start a background command'), /hasPendingInput must return a boolean/);
      await assert.rejects(session.run('poisoned'), (error) => error.code === 'INVALID_STATE');
    } else {
      const result = await session.run('start a background command');
      assert.equal(result.stopReason, 'end_turn');
      assert.equal(result.inputAccepted, 0);
      assert.equal(result.inputAdopted, 0);
    }
    assert.equal(calls, 1);
    assert.equal(provider.requests.length, 2);
    session.close();
  }
});

test('a second concurrent run on one session is refused', { skip }, async (t) => {
  const provider = await withProvider(t, [['text', 'first'], ['text', 'second']]);
  const { session } = open(t, { tools: [] }, provider, workspace(t));
  const first = session.run('one');
  await assert.rejects(session.run('two'), /already active/);
  assert.equal((await first).text, 'first');
});

test('a 96-byte Transcript table has no import_progress', { skip }, async (t) => {
  const provider = await withProvider(t, []);
  const { session } = open(t, { tools: [] }, provider, workspace(t));
  assert.equal(session._native.transcriptTableHasImportProgress(96), false);
  assert.equal(session._native.transcriptTableHasImportProgress(103), false);
  assert.equal(session._native.transcriptTableHasImportProgress(104), true);
});

test('directories are described in the shape of the fixture', { skip }, (t) => {
  const tables = JSON.parse(fs.readFileSync(path.join(__dirname, '../../fixtures/agentcore-json-tables-v1.json'), 'utf8'));
  const expected = tables.runtime_describe_directories;
  const runtime = new metacodes.Runtime({ tools: [] });
  t.after(() => runtime.close());
  const described = runtime.describeDirectories();
  assert.deepEqual(Object.keys(described).sort(), Object.keys(expected).sort());
  for (const name of ['shared_sessions_root', 'metacodes_sessions_root', 'metacodes_sessions_in_use']) {
    assert.deepEqual(Object.keys(described[name]).sort(), Object.keys(expected[name]).sort());
  }
  assert.ok(['some', 'none', 'unknown'].includes(described.unmoved_legacy_sessions));
});

test('each optional Session tail is read at its own end offset', { skip }, async (t) => {
  const provider = await withProvider(t, []);
  const { session } = open(t, { tools: [] }, provider, workspace(t));
  const tails = (size, abortShell) => session._native.sessionTableTails(size, abortShell);
  assert.deepEqual(tails(72, true), { runInputConstrained: false, abortShell: false });
  assert.deepEqual(tails(80, true), { runInputConstrained: true, abortShell: false });
  assert.deepEqual(tails(88, true), { runInputConstrained: true, abortShell: true });
  assert.deepEqual(tails(88, false), { runInputConstrained: true, abortShell: false });
  assert.throws(() => session.abortShell(9), (error) => error.code === 'INVALID_STATE');
  assert.throws(() => session.abortShell(0), (error) => error.code === 'INVALID_ARGUMENT');
});

test('two sessions run concurrently', { skip }, async (t) => {
  const provider = await withProvider(t, [['text', 'same'], ['text', 'same']]);
  const runtime = new metacodes.Runtime({ tools: [] });
  t.after(() => runtime.close());
  const root = workspace(t);
  const options = { baseUrl: provider.baseUrl, apiKey: 'test-key', workspace: root };
  const [a, b] = await Promise.all([
    runtime.session('mock-model', options).run('a'),
    runtime.session('mock-model', options).run('b'),
  ]);
  assert.equal(a.text, 'same');
  assert.equal(b.text, 'same');
});

test('a shell tool requires a shell policy', { skip }, async (t) => {
  const provider = await withProvider(t, []);
  const runtime = new metacodes.Runtime({ tools: ['Bash'] });
  t.after(() => runtime.close());
  assert.throws(
    () => runtime.session('mock-model', { baseUrl: provider.baseUrl, apiKey: 'k', workspace: workspace(t), tools: ['Bash'] }),
    (error) => error.code === 'INVALID_ARGUMENT',
  );
});

test('the Host reads a model task ledger from event callbacks', { skip }, async (t) => {
  const provider = await withProvider(t, [
    ['tool', 'TaskCreate', { subject: 'parser', description: 'write it', activeForm: 'writing' }],
    ['tool', 'TaskUpdate', { taskId: '1', status: 'completed', owner: 'worker' }],
    ['text', 'done'],
  ]);
  const { session } = open(t, { tools: ['TaskCreate', 'TaskUpdate'] }, provider, workspace(t), { permissionMode: 'full_access' });
  const snapshots = [];
  const result = await session.run('plan', { onEvent: () => snapshots.push(session.listTasks()) });
  const { tasks } = session.listTasks();
  assert.equal(result.stopReason, 'end_turn');
  assert.equal(tasks.length, 1);
  assert.equal(tasks[0].subject, 'parser');
  assert.equal(tasks[0].active_form, 'writing');
  assert.equal(tasks[0].owner, 'worker');
  assert.equal(tasks[0].status, 'completed');
  assert.ok(tasks[0].completed_ms > 0);
  assert.ok(snapshots.some((snapshot) => snapshot.tasks.some((row) => row.status === 'pending')));
});

test('describe and setModel', { skip }, async (t) => {
  const provider = await withProvider(t, []);
  const { session } = open(t, { tools: [] }, provider, workspace(t));
  assert.match(JSON.stringify(session.describe()), /mock-model/);
  assert.deepEqual(session.listTasks(), { tasks: [] });
  assert.deepEqual(session.listJobs().teamwork, { pending_run_id: null, runs: [] });
  assert.throws(() => session.abortTeamworkInterview('unknown'), { code: 'INVALID_STATE' });
  session.setModel('mock-model-2');
  assert.match(JSON.stringify(session.describe()), /mock-model-2/);
});

test('unknown built-in tools are rejected', { skip }, () => {
  assert.throws(() => new metacodes.Runtime({ tools: ['Telepathy'] }), /unknown built-in tools/);
});

// A regression of the tests below hangs instead of failing (AgentCore waits
// for a call that never completes), so each carries a timeout.
const TIMEOUT = 30_000;

function runNodeChild(label, args, options) {
  const child = spawnSync(process.execPath, args, { encoding: 'utf8', timeout: TIMEOUT, ...options });
  assert.equal(child.status, 0, `${label}: ${child.error || child.signal || child.status}\n${child.stdout}\n${child.stderr}`);
  return child;
}

function workerChild(t, scenario) {
  const child = runNodeChild(scenario, [path.join(__dirname, 'worker_termination.js'), scenario, workspace(t)]);
  assert.match(child.stdout, /process survived/);
}

test('terminating the only Worker using the addon during a model request leaves the process alive', { skip }, (t) => {
  for (let i = 0; i < 10; i++) workerChild(t, 'model');
});

test('the model wait reproducer survives ten consecutive Worker terminations from sdk/node', { skip }, (t) => {
  const root = workspace(t);
  const cwd = path.join(__dirname, '..');
  const env = { ...process.env, TMPDIR: root, TMP: root, TEMP: root };
  for (let i = 1; i <= 10; i++) {
    const label = `worker_model_repro.cjs ${i}/10 (${process.platform}-${process.arch}, Node ${process.version})`;
    const child = runNodeChild(label, ['test/worker_model_repro.cjs'], { cwd, env });
    const output = child.stdout.trim();
    assert.equal(output, '进程还在', label);
    t.diagnostic(`${label} stdout=${output} exit=${child.status}`);
  }
});

test('a terminated Worker sends no further requests and cannot execute a late tool call', { skip }, (t) => {
  workerChild(t, 'late');
});

test('terminating Workers waiting for JS releases their threads and leaves other Sessions usable', { skip }, (t) => {
  workerChild(t, 'callbacks');
});

for (const phase of ['admission', 'host', 'stream', 'requestToolStream']) {
  test(`terminating a Worker during synchronous ${phase} callback aborts before waking the Run thread`, { skip, timeout: TIMEOUT }, (t) => {
    workerChild(t, `escape:${phase}`);
  });
}

test('terminating a Worker during an async dynamic MCP callback applied after Session creation sends no Turn 2 request, while normal MCP replacement preserves active Sessions', { skip, timeout: TIMEOUT }, async (t) => {
  workerChild(t, 'dynamic_mcp');

  const root = workspace(t);
  const oldPeer = mcpFixture('old_dyn', 1);
  const nextPeer = mcpFixture('next_dyn', 2);
  let releaseHold;
  let enteredHold;
  const holdEntered = new Promise((resolve) => { enteredHold = resolve; });
  const holdGate = new Promise((resolve) => { releaseHold = resolve; });
  const holdTool = metacodes.tool({
    name: 'sibling_hold',
    handler: async () => {
      enteredHold();
      await holdGate;
      return 'sibling-ok';
    },
  });
  const mcpStep = ['tool', '', {}];
  const provider = await withProvider(t, [
    ['tool', 'sibling_hold', {}],
    mcpStep,
    ['echo'],
    ['echo'],
  ]);
  const runtime = new metacodes.Runtime({ tools: [], hostTools: [holdTool] });
  t.after(() => runtime.close());
  const sibling = runtime.session('mock-model', {
    baseUrl: provider.baseUrl, apiKey: 'test-key', workspace: root, permissionMode: 'full_access', tools: ['sibling_hold'],
  });
  const mcpSession = runtime.session('mock-model', {
    baseUrl: provider.baseUrl, apiKey: 'test-key', workspace: root, permissionMode: 'full_access', tools: [],
  });
  await runtime.applyMcpConfiguration({ desiredRevision: 1n, servers: [oldPeer.server] });
  mcpSession.updateMcpSelection(oldPeer.select('echo'));
  mcpStep[1] = mcpSession.describe().mcp.tools[0].model_name;

  const siblingRun = sibling.run('hold sibling');
  await holdEntered;
  const mcpRes = await mcpSession.run('use old mcp');
  assert.equal(mcpRes.stopReason, 'end_turn');
  await runtime.applyMcpConfiguration({ desiredRevision: 2n, servers: [nextPeer.server] });
  mcpSession.updateMcpSelection(nextPeer.select('other'));
  assert.equal(await oldPeer.firstClose, oldPeer.opened[0]);
  releaseHold();
  const siblingRes = await siblingRun;
  assert.equal(siblingRes.stopReason, 'end_turn');
  assert.match(siblingRes.text, /sibling-ok/);
});

test('terminating a Worker during pre-admission manual compaction cancels compaction without sending a summary request or stalling teardown', { skip, timeout: TIMEOUT }, (t) => {
  workerChild(t, 'compact_early:in_kernel');
});

test('normal synchronous throws and async rejections in JS callbacks preserve error semantics without aborting turns', { skip, timeout: TIMEOUT }, async (t) => {
  const { Worker } = require('node:worker_threads');
  const root = workspace(t);
  const runChecks = async () => {
    for (const asyncMode of [false, true]) {
      const hostTool = metacodes.tool({
        name: 'broken_host',
        handler: () => {
          if (asyncMode) return Promise.reject(new Error('host boom'));
          throw new Error('host boom');
        },
      });
      const hostProvider = await startMockProvider([['tool', 'broken_host', {}], ['echo']]);
      const hostRuntime = new metacodes.Runtime({ tools: [], hostTools: [hostTool] });
      try {
        const session = hostRuntime.session('mock-model', {
          baseUrl: hostProvider.baseUrl, apiKey: 'test-key', workspace: root, permissionMode: 'full_access',
        });
        const res = await session.run('run host');
        assert.equal(res.stopReason, 'end_turn');
        assert.equal(res.turns, 2);
        assert.match(res.text, /host boom/);
        assert.equal(hostProvider.requests.length, 2);
      } finally {
        hostRuntime.close();
        await hostProvider.close();
      }

      const streamSpec = {
        name: 'broken_stream',
        handler(args, { sink }) {
          sink.write(Buffer.from('partial'));
          if (asyncMode) return Promise.reject(new Error('stream boom'));
          throw new Error('stream boom');
        },
      };
      const streamProvider = await startMockProvider([['tool', 'broken_stream', {}], ['echo']]);
      const streamRuntime = new metacodes.Runtime({ tools: [], hostStreamTools: [streamSpec] });
      try {
        const session = streamRuntime.session('mock-model', {
          baseUrl: streamProvider.baseUrl, apiKey: 'test-key', workspace: root, permissionMode: 'full_access',
        });
        const res = await session.run('run stream');
        assert.equal(res.stopReason, 'end_turn');
        assert.equal(res.turns, 2);
        assert.match(res.text, /stream boom/);
        assert.equal(streamProvider.requests.length, 2);
      } finally {
        streamRuntime.close();
        await streamProvider.close();
      }

      const peer = mcpFixture('err', 9, {
        requestToolStream({ sink }) {
          sink.write(Buffer.from('{'));
          if (asyncMode) return Promise.reject(new Error('mcp boom'));
          throw new Error('mcp boom');
        },
      });
      const mcpCall = ['tool', '', {}];
      const mcpProvider = await startMockProvider([mcpCall, ['echo']]);
      const mcpRuntime = new metacodes.Runtime({ tools: [], mcpServers: [peer.server] });
      try {
        await mcpRuntime.refreshMcp();
        const session = mcpRuntime.session('mock-model', {
          baseUrl: mcpProvider.baseUrl, apiKey: 'test-key', workspace: root, permissionMode: 'full_access',
          mcpSelection: peer.select('echo'),
        });
        mcpCall[1] = session.describe().mcp.tools[0].model_name;
        const res = await session.run('run mcp');
        assert.equal(res.stopReason, 'end_turn');
        assert.equal(res.turns, 2);
        assert.equal(mcpProvider.requests.length, 2);
      } finally {
        mcpRuntime.close();
        await mcpProvider.close();
      }

      const askTool = metacodes.tool({ name: 'needs_perm', handler: () => 'ok' });
      const uiProvider = await startMockProvider([['tool', 'needs_perm', {}], ['echo'], ['text', 'recovered']]);
      const uiRuntime = new metacodes.Runtime({ tools: [], hostTools: [askTool] });
      try {
        const session = uiRuntime.session('mock-model', {
          baseUrl: uiProvider.baseUrl, apiKey: 'test-key', workspace: root,
          onUiRequest: () => {
            if (asyncMode) return Promise.reject(new Error('ui boom'));
            throw new Error('ui boom');
          },
        });
        await assert.rejects(session.run('ask'), /ui boom/);
        const after = await session.run('next');
        assert.equal(after.stopReason, 'end_turn');
        assert.equal(after.text, 'recovered');
      } finally {
        uiRuntime.close();
        await uiProvider.close();
      }
    }

    const evProvider = await startMockProvider([['text', 'survived'], ['text', 'survived']]);
    const evRuntime = new metacodes.Runtime({ tools: [] });
    try {
      const session = evRuntime.session('mock-model', {
        baseUrl: evProvider.baseUrl, apiKey: 'test-key', workspace: root,
      });
      await assert.rejects(session.run('first', { onEvent: () => { throw new Error('event boom'); } }), /event boom/);
      const second = await session.run('second');
      assert.equal(second.stopReason, 'end_turn');
      assert.equal(second.text, 'survived');
    } finally {
      evRuntime.close();
      await evProvider.close();
    }

    const gateProvider = await startMockProvider([]);
    const gateRuntime = new metacodes.Runtime({ tools: [] });
    try {
      const s1 = gateRuntime.session('mock-model', { baseUrl: gateProvider.baseUrl, apiKey: 'test-key', workspace: root });
      await assert.rejects(s1.run('gate sync', { requestGate: () => { throw new Error('gate sync boom'); } }), /gate sync boom/);
      const s2 = gateRuntime.session('mock-model', { baseUrl: gateProvider.baseUrl, apiKey: 'test-key', workspace: root });
      await assert.rejects(s2.run('gate async', { requestGate: () => Promise.resolve(true) }), TypeError);
    } finally {
      gateRuntime.close();
      await gateProvider.close();
    }

    for (const asyncPending of [false, true]) {
      const pendProvider = await startMockProvider([
        ['tool', 'Bash', { command: 'sleep 30', run_in_background: true }], ['text', 'after'],
      ]);
      const pendRuntime = new metacodes.Runtime({ tools: ['Bash'] });
      try {
        const session = pendRuntime.session('mock-model', {
          baseUrl: pendProvider.baseUrl, apiKey: 'test-key', workspace: root,
          permissionMode: 'full_access', shell: 'unrestricted',
          hasPendingInput: () => {
            if (asyncPending) return Promise.resolve(false);
            throw new Error('pending sync boom');
          },
        });
        session.setRunPolicy({ background_job_notifications: true });
        await assert.rejects(session.run('bg'), asyncPending ? TypeError : /pending sync boom/);
      } finally {
        pendRuntime.close();
        await pendProvider.close();
      }
    }

    for (const rawThrown of [new Error('raw boundary error'), null]) {
      let releaseSibling;
      let siblingEntered;
      const siblingReady = new Promise((resolve) => { siblingEntered = resolve; });
      const siblingGate = new Promise((resolve) => { releaseSibling = resolve; });
      const rawTool = metacodes.tool({ name: 'raw_throw', handler: () => 'unreachable' });
      const keepTool = metacodes.tool({
        name: 'keep_alive',
        handler: async () => {
          siblingEntered();
          await siblingGate;
          return 'sibling-survived';
        },
      });
      const rawProvider = await startMockProvider([
        ['tool', 'keep_alive', {}],
        ['tool', 'raw_throw', {}],
        ['echo'],
        ['echo'],
      ]);
      const rawRuntime = new metacodes.Runtime({ tools: [], hostTools: [rawTool, keepTool] });
      rawRuntime._dispatchTool = function (handle, index, args, context) {
        if (index === 0) throw rawThrown;
        return metacodes.Runtime.prototype._dispatchTool.call(this, handle, index, args, context);
      };
      try {
        const siblingSession = rawRuntime.session('mock-model', {
          baseUrl: rawProvider.baseUrl, apiKey: 'test-key', workspace: root,
          permissionMode: 'full_access', tools: ['keep_alive'],
        });
        const throwingSession = rawRuntime.session('mock-model', {
          baseUrl: rawProvider.baseUrl, apiKey: 'test-key', workspace: root,
          permissionMode: 'full_access', tools: ['raw_throw'],
        });
        const siblingRun = siblingSession.run('hold sibling');
        await siblingReady;
        const throwRes = await throwingSession.run('hit native boundary');
        assert.equal(throwRes.stopReason, 'end_turn');
        assert.equal(throwRes.turns, 2);
        assert.match(throwRes.text, /tool dispatch failed/);
        releaseSibling();
        const siblingRes = await siblingRun;
        assert.equal(siblingRes.stopReason, 'end_turn');
        assert.match(siblingRes.text, /sibling-survived/);
      } finally {
        rawRuntime.close();
        await rawProvider.close();
      }
    }
  };

  await runChecks();

  const workerScript = `
    const { parentPort, workerData } = require('node:worker_threads');
    const assert = require('node:assert/strict');
    const metacodes = require(workerData.sdk);
    const { startMockProvider } = require(workerData.mockProvider);
    const { mcpFixture } = require(workerData.mockMcp);
    const root = workerData.root;
    (${runChecks.toString()})()
      .then(() => parentPort.postMessage({ ok: true }))
      .catch((err) => parentPort.postMessage({ ok: false, stack: String((err && err.stack) || err) }));
  `;
  const w = new Worker(workerScript, {
    eval: true,
    workerData: {
      sdk: path.resolve(__dirname, '..'),
      mockProvider: path.resolve(__dirname, 'mock_provider.js'),
      mockMcp: path.resolve(__dirname, 'mock_mcp.js'),
      root: workspace(t),
    },
  });
  const ac = new AbortController();
  const timer = setTimeout(() => ac.abort(new Error('worker callback check timeout')), 20_000);
  try {
    const [msg] = await Promise.race([
      require('node:events').once(w, 'message', { signal: ac.signal }),
      require('node:events').once(w, 'exit', { signal: ac.signal }).then(([c]) => [{ ok: false, stack: `exited ${c}` }]),
    ]);
    assert.equal(msg.ok, true, msg.stack);
  } finally {
    clearTimeout(timer);
    ac.abort();
    await w.terminate();
  }
});

test('Worker Runtime creation rollback, concurrent cold Worker loads and stream sink teardown leave no leaked handles', { skip, timeout: TIMEOUT }, (t) => {
  workerChild(t, 'rollback');
  workerChild(t, 'stream_write');
  workerChild(t, 'cold_load');
});

// -- results a handler cannot serialize ------------------------------------

test('a tool result JSON.stringify throws on is a model-visible error, not a crash', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['tool', 'big', {}], ['echo']]);
  const big = metacodes.tool({ name: 'big', description: 'Returns a BigInt.', handler: () => ({ n: 1n }) });
  const { session } = open(t, { tools: [], hostTools: [big] }, provider, workspace(t), { permissionMode: 'full_access' });
  const result = await session.run('go');
  assert.match(result.text, /TypeError/);
  assert.equal(result.stopReason, 'end_turn');
});

test('a tool result JSON.stringify drops is a model-visible error', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['tool', 'fn', {}], ['echo']]);
  const fn = metacodes.tool({ name: 'fn', description: 'Returns a function.', handler: () => () => 1 });
  const { session } = open(t, { tools: [], hostTools: [fn] }, provider, workspace(t), { permissionMode: 'full_access' });
  const result = await session.run('go');
  assert.match(result.text, /fn result is not JSON-serializable/);
});

test('a UI answer JSON.stringify throws on rejects the Run and the session survives', { skip, timeout: TIMEOUT }, async (t) => {
  const root = workspace(t);
  const target = path.join(root, 'out.txt');
  const provider = await withProvider(t, [
    ['tool', 'Write', { file_path: target, content: 'x' }], ['text', 'unused'], ['text', 'second'],
  ]);
  const { session } = open(t, { tools: ['Write'] }, provider, root, { onUiRequest: () => ({ bad: 1n }) });
  await assert.rejects(session.run('write'), TypeError);
  assert.equal(fs.existsSync(target), false);
  const again = await session.run('hi');
  assert.equal(again.text, 'second');
});

test('a handler rejecting with a value that has no string form still answers the call', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['tool', 'odd', {}], ['echo']]);
  const odd = metacodes.tool({ name: 'odd', description: 'Throws a bare object.', handler: () => { throw Object.create(null); } });
  const { session } = open(t, { tools: [], hostTools: [odd] }, provider, workspace(t), { permissionMode: 'full_access' });
  const result = await session.run('go');
  assert.match(result.text, /Error/);
  assert.equal(result.stopReason, 'end_turn');
});

// -- an active Run: submit, abort, close -----------------------------------

function blockingTool() {
  let release;
  let started;
  const startedPromise = new Promise((resolve) => { started = resolve; });
  const released = new Promise((resolve) => { release = resolve; });
  const wait = metacodes.tool({
    name: 'wait',
    description: 'Waits for the test.',
    // Capped so a broken test fails instead of holding the suite.
    // unref(): the cap must not keep the test process alive after the suite.
    handler: async () => {
      started();
      await Promise.race([released, new Promise((resolve) => setTimeout(resolve, 10_000).unref())]);
      return 'waited';
    },
  });
  return { wait, started: startedPromise, release };
}

test('submit hands the active Run more input', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['tool', 'wait', {}], ['text', 'done']]);
  const { wait, started, release } = blockingTool();
  const { session } = open(t, { tools: [], hostTools: [wait] }, provider, workspace(t), { permissionMode: 'full_access' });
  const run = session.run('start');
  await started;
  session.submit('and mention the weather');
  release();
  const result = await run;
  assert.equal(result.inputAccepted, 1);
  assert.equal(result.inputAdopted, 1);
  assert.match(JSON.stringify(provider.requests[1].messages), /and mention the weather/);
});

test('submit accepts exact input ids and the library rejects a duplicate within the Run', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['tool', 'wait', {}], ['text', 'done']]);
  const { wait, started, release } = blockingTool();
  const { session } = open(t, { tools: [], hostTools: [wait] }, provider, workspace(t), { permissionMode: 'full_access' });
  const run = session.run('start');
  await started;
  const id = 2n ** 64n - 1n;
  let result;
  try {
    assert.equal(session.submit('one', id), 1);
    assert.throws(() => session.submit('zero', 0n), { name: 'AgentCoreError', code: 'INVALID_ARGUMENT' });
    assert.throws(() => session.submit('duplicate', id), { name: 'AgentCoreError', code: 'INVALID_ARGUMENT' });
    assert.throws(() => session.submit('wrong type', 1), TypeError);
    assert.throws(() => session.submit('overflow', id + 1n), RangeError);
    assert.throws(() => session.submit('negative', -1n), RangeError);
    assert.equal(session.submit('two', id - 1n), 2);
    assert.equal(session.submit('three', 1n), 3);
    assert.equal(session.submit('four'), 4);
  } finally {
    release();
    result = await run;
  }
  assert.equal(result.inputAdopted, 4);
  assert.doesNotMatch(JSON.stringify(provider.requests[1].messages), /duplicate|overflow/);
});

const BACKGROUND_TASK = { description: 'echo', prompt: 'Echo one', run_in_background: true };

async function waitForAgentJob(session) {
  for (let attempt = 0; attempt < 1000; attempt += 1) {
    const agents = (session.listJobs().agent || []);
    if (agents.length === 1 && agents[0].status !== 'running') return agents[0];
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  throw new Error('the background sub-agent did not finish');
}

test('a background sub-agent calls a Host tool after its Run returned, with the Run and the listed job', { skip, timeout: TIMEOUT }, async (t) => {
  const seen = [];
  const echo = metacodes.tool({
    name: 'echo',
    description: 'Echo a value.',
    inputSchema: { type: 'object', properties: { text: { type: 'string' } }, required: ['text'] },
    handler: (args, context) => {
      seen.push(context);
      return 'host-ok';
    },
  });
  const provider = await withProvider(t, [['tool', 'Task', BACKGROUND_TASK], ['tool', 'echo', { text: 'hello' }], ['echo']]);
  const { session } = open(t, { tools: ['Task'], hostTools: [echo] }, provider, workspace(t), { permissionMode: 'auto' });
  await session.run('PARENT delegate', { maxTurns: 1 });
  const job = await waitForAgentJob(session);
  assert.equal(seen.length, 1);
  assert.equal(seen[0].runId, 1n);
  assert.equal(seen[0].jobId, job.id);
  assert.ok(seen[0].sessionId.length > 0);
  assert.equal(job.status, 'done');
  assert.match(JSON.stringify(provider.requests[2].messages), /host-ok/);
  session.close();
});

test('background Host tools off hides the Host tool from the background sub-agent', { skip, timeout: TIMEOUT }, async (t) => {
  const echo = metacodes.tool({ name: 'echo', description: 'Echo a value.', handler: () => { throw new Error('must not run'); } });
  const provider = await withProvider(t, [['tool', 'Task', BACKGROUND_TASK], ['text', 'child done']]);
  const { session } = open(t, { tools: ['Task'], hostTools: [echo] }, provider, workspace(t), { permissionMode: 'auto', backgroundHostTools: false });
  await session.run('PARENT delegate', { maxTurns: 1 });
  await waitForAgentJob(session);
  session.close();
  assert.ok(provider.requests[0].tools.some((advertised) => advertised.name === 'echo'));
  assert.ok(!provider.requests[1].tools.some((advertised) => advertised.name === 'echo'));
});

test('close returns while a background Host call is pending, and the background sub-agent makes no further request', { skip, timeout: TIMEOUT }, async (t) => {
  let entered;
  const enteredPromise = new Promise((resolve) => { entered = resolve; });
  const hold = metacodes.tool({
    name: 'hold',
    description: 'Never answers.',
    handler: () => {
      entered();
      return new Promise(() => {});
    },
  });
  const provider = await withProvider(t, [['tool', 'Task', BACKGROUND_TASK], ['tool', 'hold', {}], ['text', 'never sent']]);
  const { session } = open(t, { tools: ['Task'], hostTools: [hold] }, provider, workspace(t), { permissionMode: 'auto' });
  await session.run('PARENT delegate', { maxTurns: 1 });
  await enteredPromise;
  session.close();
  assert.equal(session._handle, null);
  assert.equal(provider.requests.length, 2);
});

test('close and stopBackgroundWork from a background Host callback return BUSY, and the call still answers its result', { skip, timeout: TIMEOUT }, async (t) => {
  let session;
  const outcomes = {};
  const probe = metacodes.tool({
    name: 'probe',
    description: 'Tries to close its own Session.',
    handler: () => {
      try { session.close(); outcomes.close = 'closed'; } catch (error) { outcomes.close = error.code; }
      try { session.stopBackgroundWork(); outcomes.stop = 'stopped'; } catch (error) { outcomes.stop = error.code; }
      return 'host-ok';
    },
  });
  const provider = await withProvider(t, [['tool', 'Task', BACKGROUND_TASK], ['tool', 'probe', {}], ['echo']]);
  ({ session } = open(t, { tools: ['Task'], hostTools: [probe] }, provider, workspace(t), { permissionMode: 'auto' }));
  await session.run('PARENT delegate', { maxTurns: 1 });
  const job = await waitForAgentJob(session);
  assert.deepEqual(outcomes, { close: 'BUSY', stop: 'BUSY' });
  assert.equal(job.status, 'done');
  assert.match(JSON.stringify(provider.requests[2].messages), /host-ok/);
  assert.doesNotMatch(JSON.stringify(provider.requests[2].messages), /session closing/);
  session.close();
  assert.equal(session._handle, null);
});

test('two worker threads each refuse a close from their own handler without overwriting each other', { skip, timeout: TIMEOUT }, async (t) => {
  const { Worker } = require('node:worker_threads');
  const script = `
    const { parentPort, workerData } = require('node:worker_threads');
    const fs = require('node:fs');
    const os = require('node:os');
    const path = require('node:path');
    const metacodes = require(workerData.entry);
    const { startMockProvider } = require(workerData.mock);
    const pause = () => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 100);
    (async () => {
      const outcomes = [];
      for (let round = 0; round < 3; round += 1) {
        const provider = await startMockProvider([['tool', 'Task', ${JSON.stringify(BACKGROUND_TASK)}], ['tool', 'probe', {}], ['echo']]);
        const root = fs.mkdtempSync(path.join(os.tmpdir(), 'metacodes-worker-'));
        const seen = {};
        let session;
        const probe = metacodes.tool({
          name: 'probe',
          description: 'Tries to close its own Session.',
          handler: () => {
            pause();
            try { session.close(); seen.close = 'closed'; } catch (error) { seen.close = error.code; }
            return 'host-ok';
          },
        });
        const runtime = new metacodes.Runtime({ tools: ['Task'], hostTools: [probe] });
        session = runtime.session('mock-model', { baseUrl: provider.baseUrl, apiKey: 'test-key', workspace: root, permissionMode: 'auto' });
        await session.run('PARENT delegate', { maxTurns: 1 });
        for (let attempt = 0; attempt < 1000; attempt += 1) {
          const agents = session.listJobs().agent || [];
          if (agents.length === 1 && agents[0].status !== 'running') break;
          await new Promise((resolve) => setTimeout(resolve, 10));
        }
        outcomes.push(seen.close);
        runtime.close();
        provider.close();
        fs.rmSync(root, { recursive: true, force: true });
      }
      parentPort.postMessage({ outcomes });
    })().catch((error) => parentPort.postMessage({ error: String((error && error.stack) || error) }));
  `;
  const runWorker = () => new Promise((resolve, reject) => {
    const worker = new Worker(script, {
      eval: true,
      workerData: { entry: path.join(__dirname, '..'), mock: path.join(__dirname, 'mock_provider.js') },
    });
    worker.once('message', (message) => (message.error ? reject(new Error(message.error)) : resolve(message.outcomes)));
    worker.once('error', reject);
  });
  const [first, second] = await Promise.all([runWorker(), runWorker()]);
  assert.deepEqual(first, ['BUSY', 'BUSY', 'BUSY']);
  assert.deepEqual(second, ['BUSY', 'BUSY', 'BUSY']);
});

test('updateCredential from a tool changes the next request', { skip, timeout: TIMEOUT }, async (t) => {
  let session;
  const rotate = metacodes.tool({
    name: 'rotate',
    description: 'Rotates the provider key.',
    handler: async () => {
      session.updateCredential('rotated-key');
      return 'rotated';
    },
  });
  const provider = await withProvider(t, [['tool', 'rotate', {}], ['text', 'done'], ['text', 'again']]);
  ({ session } = open(t, { tools: [], hostTools: [rotate] }, provider, workspace(t), { permissionMode: 'full_access', apiKey: 'first-key' }));
  const result = await session.run('rotate the key');
  assert.equal(result.text, 'done');
  assert.throws(() => session.updateCredential('bad key'), (error) => !String(error.message).includes('bad key'));
  await session.run('once more');
  // The Run's first request used the creation key; the turn after the tool,
  // and the next Run after the refused update, the rotated one.
  assert.deepEqual(provider.authorizations, ['Bearer first-key', 'Bearer rotated-key', 'Bearer rotated-key']);
});

test('abort stops the active Run', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['tool', 'wait', {}], ['text', 'never asked']]);
  const { wait, started, release } = blockingTool();
  const { session } = open(t, { tools: [], hostTools: [wait] }, provider, workspace(t), { permissionMode: 'full_access' });
  const run = session.run('start');
  await started;
  session.abort();
  release();
  const result = await run;
  assert.equal(result.stopReason, 'aborted');
  assert.equal(provider.requests.length, 1);
});

const HANDLER_CAP = 15_000;
const ABORT_CAP = 10_000;

function heldPromise(entered) {
  return new Promise((resolve, reject) => {
    setTimeout(resolve, HANDLER_CAP, null).unref();
    entered(resolve, reject);
  });
}

function holdingTool() {
  const calls = [];
  const waiting = [];
  const hold = metacodes.tool({
    name: 'hold',
    description: 'Answers only when the test does.',
    handler: (args, context) => heldPromise((resolve) => {
      calls.push({ context, resolve });
      for (const waiter of waiting.splice(0)) waiter();
    }),
  });
  const called = async (count = 1) => {
    while (calls.length < count) await new Promise((resolve) => { waiting.push(resolve); });
  };
  return { hold, calls, called };
}

async function abortedWithoutHandler(session, run) {
  let cap;
  const waited = new Promise((_, reject) => {
    cap = setTimeout(reject, ABORT_CAP, new Error('the Run waited for a handler that never answers'));
  });
  session.abort();
  try {
    assert.equal((await Promise.race([run, waited])).stopReason, 'aborted');
  } finally {
    clearTimeout(cap);
  }
}

function toolResults(request) {
  return request.messages
    .flatMap((message) => (Array.isArray(message.content) ? message.content : []))
    .filter((block) => block.type === 'tool_result');
}

test('Host stream writes reach ReadArtifact intact and ordinary Host tools keep their handlers', { skip, timeout: TIMEOUT }, async (t) => {
  const expected = 'abc123'.repeat(16000);
  const reads = [[], []];
  const provider = await withProvider(t, [
    ['tool', 'Stream', { id: 'large' }], ['echo'], ['tools', reads[0]], ['text', 'first half'],
    ['tools', reads[1]], ['text', 'second half'],
    ['tool', 'Plain', {}], ['echo'],
  ]);
  const writes = [];
  let call;
  const stream = {
    name: 'Stream',
    inputSchema: { type: 'object', properties: { id: { type: 'string' } } },
    async handler(args, context) {
      call = { args, context };
      const { sink } = context;
      writes.push(sink.write(new Uint8Array()));
      for (let offset = 0; offset < expected.length; offset += 2048) {
        const bytes = Buffer.from(expected.slice(offset, offset + 2048));
        writes.push(sink.write(bytes));
        bytes.fill(0);
        await new Promise((resolve) => setImmediate(resolve));
      }
      return { status: 'ok', media: 'text_utf8' };
    },
  };
  const plain = metacodes.tool({ name: 'Plain', handler: () => 'plain answer' });
  const { session } = open(t, { tools: [], hostTools: [plain], hostStreamTools: [stream] }, provider,
    workspace(t), { permissionMode: 'full_access' });
  const answer = await session.run('large');
  assert.deepEqual(call.args, { id: 'large' });
  assert.equal(call.context.runId, answer.runId);
  assert.equal(call.context.sessionId, session.describe().session_id);
  assert.equal(call.context.jobId, null);
  assert.equal(call.context.sink.maxBytes, 134217728n);
  assert.throws(() => call.context.sink.write('late'), TypeError);
  assert.equal(call.context.sink.write(Buffer.from('late')), 'closed');
  assert.ok(provider.requests[0].tools.some(({ name }) => name === 'ReadArtifact'));
  assert.deepEqual(new Set(writes), new Set(['ok']));
  const receipt = JSON.parse(answer.text.slice('saw: '.length));
  assert.equal(receipt.projection, 'artifact');
  assert.equal(receipt.original_bytes, expected.length);
  assert.equal(receipt.sha256, createHash('sha256').update(expected).digest('hex'));
  assert.ok(answer.text.length < expected.length);
  const parts = [];
  for (const batch of reads) {
    let offset = parts.at(-1)?.next_offset ?? 0;
    for (let i = 0; i < 3; i++, offset += 16000) {
      batch.push(['ReadArtifact', { artifact_id: receipt.artifact_id, offset, limit: 16000 }]);
    }
    await session.run('read next three chunks');
    parts.push(...toolResults(provider.requests.at(-1)).slice(-batch.length).map(({ content }) => JSON.parse(content)));
  }
  assert.equal(parts.at(-1).next_offset, null);
  assert.equal(parts.map(({ data }) => data).join(''), expected);
  assert.match((await session.run('plain')).text, /plain answer/);
});

test('Host streams commit small JSON and binary results as artifacts', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['tool', 'Stream', {}], ['text', 'json'], ['tool', 'Stream', {}], ['text', 'binary']]);
  const receipts = [];
  const stream = { name: 'Stream', handler(args, { sink }) {
    const json = receipts.length === 0;
    sink.write(json ? Buffer.from('{}') : Uint8Array.of(0, 1, 2));
    return { status: 'ok', media: json ? 'json' : 'binary' };
  } };
  const { session } = open(t, { tools: [], hostStreamTools: [stream] }, provider, workspace(t), {
    permissionMode: 'full_access',
    onEvent(event) {
      if (event.tool_result) receipts.push(JSON.parse(event.tool_result.content));
    },
  });
  await session.run('json');
  await session.run('binary');
  assert.deepEqual(receipts.map(({ projection, media_type, original_bytes }) => [projection, media_type, original_bytes]), [
    ['artifact', 'application/json', 2], ['artifact', 'application/octet-stream', 3],
  ]);
});

test('Host stream failures discard every partial byte and report the failure to the model', { skip, timeout: TIMEOUT }, async (t) => {
  const partial = Buffer.from('uncommitted bytes');
  const artifact_id = 'sha256:' + createHash('sha256').update(partial).digest('hex');
  for (const [result, reason] of [
    [() => { throw new metacodes.ToolError('broken stream'); }, /broken stream/],
    [async () => ({ status: 'failed', detail: 'failed stream' }), /failed stream/],
    [() => ({ status: 'rejected', detail: 'declined stream' }), /declined stream/],
    [() => ({ status: 'ok' }), /media/],
    [() => ({ status: 'ok', media: 'json', detail: 'illegal' }), /detail/],
  ]) {
    const provider = await withProvider(t, [
      ['tool', 'Stream', {}], ['echo'], ['tool', 'ReadArtifact', { artifact_id, offset: 0, limit: 100 }], ['echo'],
    ]);
    let written;
    const stream = { name: 'Stream', handler(args, { sink }) {
      written = sink.write(partial);
      return result();
    } };
    const { session } = open(t, { tools: [], hostStreamTools: [stream] }, provider, workspace(t), { permissionMode: 'full_access' });
    assert.match((await session.run('fail')).text, reason);
    assert.equal(written, 'ok');
    assert.equal(toolResults(provider.requests[1])[0].is_error, true);
    assert.match((await session.run('read back')).text, /ArtifactNotFound/);
  }
});

test('a fatal Host stream failure ends the Run and closes the sink', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['tool', 'Stream', {}]]);
  let saved;
  const stream = { name: 'Stream', handler(args, { sink }) {
    saved = sink;
    sink.write(Uint8Array.of(1));
    return { status: 'fatal' };
  } };
  const { session } = open(t, { tools: [], hostStreamTools: [stream] }, provider, workspace(t), { permissionMode: 'full_access' });
  await assert.rejects(session.run('fail'), coreError('CALLBACK_FAILED'));
  assert.equal(provider.requests.length, 1);
  assert.equal(saved.write(Uint8Array.of(2)), 'closed');
});

test('Host stream writes report the latched size failure even if the handler returns success', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['tool', 'Stream', {}], ['echo']]);
  const writes = [];
  const stream = { name: 'Stream', handler(args, { sink }) {
    writes.push(sink.write(new Uint8Array(Number(sink.maxBytes) + 1)), sink.write(Uint8Array.of(1)));
    return { status: 'ok', media: 'binary' };
  } };
  const { session } = open(t, { tools: [], hostStreamTools: [stream] }, provider, workspace(t), { permissionMode: 'full_access' });
  assert.match((await session.run('overflow')).text, /ArtifactTooLarge/);
  assert.deepEqual(writes, ['too_large', 'too_large']);
});

test('aborting a Run releases a waiting Host stream independently of background streams', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['tool', 'Task', BACKGROUND_TASK], ['tool', 'hold', {}], ['tool', 'hold', {}]]);
  const { hold, calls, called } = holdingTool();
  const { session } = open(t, { tools: ['Task'], hostStreamTools: [hold] }, provider, workspace(t), { permissionMode: 'full_access' });
  const run = session.run('delegate');
  await called(2);
  const foreground = calls.find(({ context }) => context.jobId === null);
  const background = calls.find(({ context }) => context.jobId !== null);
  const chunk = Buffer.from('partial');
  assert.equal(foreground.context.sink.write(chunk), 'ok');
  assert.equal(background.context.sink.write(chunk), 'ok');
  await abortedWithoutHandler(session, run);
  assert.equal(foreground.context.signal.aborted, true);
  assert.ok(['closed', 'aborted'].includes(foreground.context.sink.write(chunk)));
  assert.equal(background.context.signal.aborted, false);
  assert.equal(background.context.sink.write(chunk), 'ok');
  await session.stopBackgroundWorkAsync();
  assert.equal(background.context.signal.aborted, true);
  session.close();
  for (const { context, resolve } of calls) {
    assert.equal(context.sink.write(chunk), 'closed');
    resolve({ status: 'ok', media: 'text_utf8' });
  }
});

test('a background sub-agent can finish a Host stream after its parent Run returns', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['tool', 'Task', BACKGROUND_TASK], ['tool', 'hold', {}], ['echo']]);
  const { hold, calls, called } = holdingTool();
  const { session } = open(t, { tools: ['Task'], hostStreamTools: [hold] }, provider, workspace(t), { permissionMode: 'auto' });
  const result = await session.run('delegate', { maxTurns: 1 });
  await called();
  const [{ context, resolve }] = calls;
  assert.equal(context.runId, result.runId);
  assert.equal(context.sink.write(Buffer.from('child reply')), 'ok');
  resolve({ status: 'ok', media: 'text_utf8' });
  const job = await waitForAgentJob(session);
  assert.equal(context.jobId, job.id);
  assert.equal(job.status, 'done');
  assert.match(JSON.stringify(toolResults(provider.requests[2])), /child reply/);
});

function processPackage(root) {
  const manifest = path.join(root, '.metacodes-plugin');
  fs.mkdirSync(manifest);
  const protocol = { schema: 'metacodes.plugin-process/v1', protocol_major: 1, plugin_id: 'acme.review', plugin_version: '1.0.0' };
  const handshake = {
    ...protocol, operation: 'handshake', capabilities: ['host_tool'], cancellation: 'terminate_process_group',
    limits: { max_request_frame_bytes: 2048, max_response_bytes: 65536 },
    tools: [{ name: 'Echo', description: 'Echo input', input_schema: {
      type: 'object', properties: { text: { type: 'string' } }, required: ['text'],
    } }],
  };
  const result = { ...protocol, operation: 'call_result', tool: 'Echo', status: 'ok', content: 'plugin answer' };
  const script = `#!/bin/sh
if [ "$1" = handshake ]; then
  : > handshake.marker
  body='${JSON.stringify(handshake)}'
else
  body='${JSON.stringify(result)}'
fi
printf 'Content-Length: %s\\r\\n\\r\\n%s' "\${#body}" "$body"
`;
  fs.writeFileSync(path.join(root, 'plugin.sh'), script, { mode: 0o700 });
  fs.writeFileSync(path.join(manifest, 'plugin.json'), JSON.stringify({
    schema_version: 1, id: protocol.plugin_id, version: protocol.plugin_version, capabilities: handshake.capabilities,
  }));
  fs.writeFileSync(path.join(manifest, 'process.json'), JSON.stringify({
    schema_version: 1, protocol_major: 1, entrypoint: 'plugin.sh', sha256: createHash('sha256').update(script).digest('hex'),
    handshake_timeout_ms: 10000, call_timeout_ms: 10000, max_response_bytes: 65536,
  }));
  return { root, layer: 'project' };
}

test('process plugins handshake at construction and require Session selection', { skip, timeout: TIMEOUT }, async (t) => {
  const root = workspace(t);
  const source = processPackage(root);
  const options = { tools: [], processPlugins: [source] };
  if (process.platform === 'win32') {
    assert.throws(() => new metacodes.Runtime(options),
      (error) => coreError('INVALID_ARGUMENT')(error) && /ProcessPluginsUnsupported/.test(error.diagnostic));
    return;
  }
  assert.throws(() => new metacodes.Runtime({ processPlugins: [{ ...source, root: workspace(t) }] }),
    (error) => coreError('INVALID_ARGUMENT')(error) && /PackageManifestMissing/.test(error.diagnostic));
  const name = 'acme_dreview__Echo';
  const provider = await withProvider(t, [['text', 'no tools'], ['tool', name, { text: 'hello' }], ['echo']]);
  const { runtime, session } = open(t, options, provider, root);
  assert.ok(fs.existsSync(path.join(root, 'handshake.marker')));
  await session.run('no selection');
  assert.ok(!provider.requests[0].tools?.some((tool) => tool.name === name));
  const selected = runtime.session('mock-model', {
    apiKey: 'test-key', baseUrl: provider.baseUrl, workspace: root, tools: [name], onUiRequest: (request) => request.allowOnce(),
  });
  assert.match((await selected.run('call plugin')).text, /plugin answer/);
  assert.ok(provider.requests[1].tools.some((tool) => tool.name === name));
});

test('team tools are opt-in and the Host drives spawning, mailbox delivery and restore', { skip, timeout: TIMEOUT }, async (t) => {
  const teamName = 'crew-' + randomBytes(6).toString('hex');
  const provider = await withProvider(t, [
    ['tool', 'TeamCreate', { name: teamName }], ['tool', 'SpawnTeammate', { name: 'solver', prompt: 'fix the parser' }],
    ['text', 'delegated'], ['tool', 'SendMessage', { to: 'team-lead', message: 'fixed the parser', summary: 'done' }],
    ['text', 'idle'],
  ]);
  const root = workspace(t);
  const base = { apiKey: 'test-key', baseUrl: provider.baseUrl, workspace: root, workspaceHome: root, permissionMode: 'full_access' };
  const tools = ['TeamCreate', 'SpawnTeammate'];
  for (const options of [{}, { enableTeams: false }]) {
    const disabled = new metacodes.Runtime({ tools: [], ...options });
    assert.throws(() => disabled.session('mock-model', { ...base, tools }), coreError('INVALID_ARGUMENT'));
    disabled.close();
  }
  for (const name of [...tools, 'TeamDelete', 'SendMessage']) {
    assert.throws(() => new metacodes.Runtime({ enableTeams: true, tools: [name] }), /unknown built-in tools/);
  }
  const { runtime, session: lead } = open(t, { tools: [], enableTeams: true }, provider, root, {
    ...base, team: { role: 'lead' }, tools,
  });
  assert.deepEqual(lead.describeTeam(), { team: null });
  assert.deepEqual(lead.pollTeam(), { input: null });
  const send = () => lead.deliverMessage({ to: 'solver', text: 'please rebase' });
  for (const pending of [send, () => lead.readInbox(), () => lead.takeSpawn()]) {
    assert.throws(pending, (error) => coreError('INVALID_STATE')(error) && error.refusal.error === 'no_team');
  }
  const run = lead.run('delegate');
  for (const operation of [() => lead.describeTeam(), () => lead.pollTeam(), send, () => lead.readInbox(), () => lead.takeSpawn()]) {
    assert.throws(operation, coreError('BUSY'));
  }
  assert.equal((await run).text, 'delegated');
  const { team } = lead.describeTeam();
  assert.equal(team.name, teamName);
  assert.equal(team.role, 'lead');
  const { spawn } = lead.takeSpawn({});
  assert.deepEqual(team.pending_spawns, [spawn]);
  assert.deepEqual(spawn, { name: 'solver', prompt: 'fix the parser', agent_type: null, effort: null, model: null });
  assert.deepEqual(lead.takeSpawn(), { spawn: null });
  assert.deepEqual(lead.describeTeam().team.pending_spawns, []);
  assert.throws(send, (error) => coreError('INVALID_ARGUMENT')(error) && error.refusal.error === 'unknown_recipient');
  const memberLease = randomBytes(12).toString('hex');
  const memberOptions = {
    ...base, tools: ['SendMessage'],
    team: { role: 'member', teamName, memberName: spawn.name, leadSessionId: lead.describe().session_id, memberLease },
  };
  const member = runtime.session('mock-model', memberOptions);
  assert.deepEqual(send(), { to: 'solver', delivered: 1 });
  assert.match(member.pollTeam().input, /please rebase/);
  await member.run(spawn.prompt);
  const inbox = lead.readInbox({});
  assert.equal(inbox.owner, 'team-lead');
  assert.equal(inbox.messages.length, 1);
  const [message] = inbox.messages;
  assert.equal(message.from, 'solver');
  assert.equal(message.text, 'fixed the parser');
  assert.equal(message.lease_id, memberLease);
  assert.equal(message.session_id, memberOptions.team.leadSessionId);
  assert.deepEqual(lead.readInbox(), inbox);
  assert.match(lead.pollTeam().input, /fixed the parser/);
  assert.deepEqual(lead.pollTeam(), { input: null });
  assert.deepEqual(lead.readInbox().messages, []);
  const checkpoint = member.exportState().data;
  member.close();
  const restored = runtime.restoreSession({ ...memberOptions, checkpoint });
  assert.equal(restored.describeTeam().team.role, 'member');
  assert.equal(restored.describeTeam().team.members[0].lease_id, memberLease);
  assert.deepEqual(send(), { to: 'solver', delivered: 1 });
  assert.match(restored.pollTeam().input, /please rebase/);
});

test('plugin, team and progress options preserve type and core errors', { skip }, (t) => {
  for (const invalid of [
    { hostStreamTools: {} }, { hostStreamTools: [{ name: 'Stream' }] }, { processPlugins: [null] },
    { processPlugins: [{ layer: 'project', root: 1 }] },
  ]) assert.throws(() => new metacodes.Runtime(invalid), TypeError);
  for (const value of [0, 1, 0n, 1n, 2n, 'true', null, {}]) {
    assert.throws(() => new metacodes.Runtime({ enableTeams: value }), TypeError);
    assert.throws(() => new metacodes.Runtime({ progressUpdates: value }), TypeError);
  }
  const runtime = new metacodes.Runtime({ enableTeams: true });
  t.after(() => runtime.close());
  const options = { apiKey: 'test-key', workspace: workspace(t) };
  assert.throws(() => runtime.session('mock-model', { ...options, team: { role: 'lead', teamName: 1 } }), TypeError);
  assert.throws(() => runtime.session('mock-model', { ...options, team: { role: 'member' } }), coreError('INVALID_ARGUMENT'));
  const session = runtime.session('mock-model', options);
  assert.throws(() => session.deliverMessage(null), TypeError);
  assert.throws(() => session.takeSpawn(''), TypeError);
  assert.throws(() => session.readInbox([]), TypeError);
});

test('progressUpdates enables reminders after three silent tool rounds', { skip, timeout: TIMEOUT }, async (t) => {
  const slow = metacodes.tool({ name: 'Slow', handler: () => new Promise((resolve) => setTimeout(resolve, 3500, 'done')) });
  const cases = [];
  for (const options of [{}, { progressUpdates: false }, { progressUpdates: true }]) {
    const provider = await withProvider(t, [
      ['tool', 'Slow', {}], ['tool', 'Slow', {}], ['tool', 'Slow', {}], ['text', 'done'],
    ]);
    const { session } = open(t, { tools: [], hostTools: [slow], ...options }, provider,
      workspace(t), { permissionMode: 'full_access' });
    cases.push({ session, provider, enabled: options.progressUpdates });
  }
  await Promise.all(cases.map(({ session }) => session.run('work')));
  for (const { provider, enabled } of cases) {
    assert.doesNotMatch(JSON.stringify(provider.requests.slice(0, 3)), /\[progress update\]/);
    if (enabled) assert.match(JSON.stringify(provider.requests[3]), /\[progress update\]/);
    else assert.doesNotMatch(JSON.stringify(provider.requests[3]), /\[progress update\]/);
  }
});

function mcpOptions(provider, root, mcpSelection) {
  return { workspace: root, workspaceHome: root, apiKey: 'test-key', baseUrl: provider.baseUrl, permissionMode: 'full_access', mcpSelection };
}

test('host MCP refresh publishes healthy tools and each Session selects its own subset', { skip, timeout: TIMEOUT }, async (t) => {
  const echo = ['tool', '', {}];
  const provider = await withProvider(t, [['text', 'empty'], echo, ['echo'], ['text', 'updated']]);
  const root = workspace(t);
  const peer = mcpFixture();
  const down = mcpFixture('down', 3, { async open() { throw new Error('offline'); } });
  const runtime = new metacodes.Runtime({
    tools: [], mcpServers: [peer.server, down.server],
    mcpCatalogLimits: { maxServers: 2n, maxNamespaceBytes: 20n, maxIssues: 16n },
  });
  t.after(() => runtime.close());
  const options = mcpOptions(provider, root, peer.select('echo'));
  assert.deepEqual(peer.opened, []);
  assert.throws(() => runtime.session('mock-model', options), coreError('MCP_NOT_REFRESHED'));
  const empty = runtime.session('mock-model', mcpOptions(provider, root));
  assert.throws(() => empty.updateMcpSelection(peer.select('echo')), coreError('MCP_NOT_REFRESHED'));
  const refreshing = runtime.refreshMcp();
  assert.throws(() => runtime.close(), coreError('BUSY'));
  assert.equal(await refreshing, 1n);
  const catalog = runtime.describeMcp();
  assert.equal(catalog.catalog_generation, 1);
  assert.equal(catalog.servers[0].server_binding_identity, Buffer.from(peer.server.serverBindingIdentity).toString('hex'));
  assert.equal(catalog.tools.length, 2);
  assert.equal(catalog.issues.length, 1);
  assert.deepEqual(peer.opened, [{ purpose: 'actual', requestedEra: '2025-11-25', timeoutMs: 5000 }]);
  assert.deepEqual(peer.notified, [[peer.opened[0], 'notifications/initialized']]);
  await empty.run('no MCP tools');
  const session = runtime.session('mock-model', options);
  echo[1] = session.describe().mcp.tools[0].model_name;
  const answer = await session.run('echo');
  assert.match(answer.text, /local\/echo/);
  assert.equal(peer.calls[0].connection, peer.opened[0]);
  assert.equal(peer.calls[0].method, 'tools/call');
  assert.equal(peer.calls[0].sink.maxBytes, 135266304n);
  assert.equal(peer.calls[0].sink.write(Buffer.from('late')), 'closed');
  assert.throws(() => session.updateMcpSelection(peer.select('missing')), coreError('INVALID_MCP_SELECTION'));
  session.updateMcpSelection(peer.select('other'));
  await session.run('updated');
  const names = (index) => provider.requests[index].tools.map((tool) => tool.name).filter((name) => name.startsWith('mcp__'));
  assert.deepEqual(names(0), []);
  assert.deepEqual(names(1), [echo[1]]);
  assert.deepEqual(names(3), [session.describe().mcp.tools[0].model_name]);
  assert.notDeepEqual(names(3), names(1));
  runtime.close();
  await peer.firstClose;
  assert.deepEqual(peer.closed, peer.opened);
  await assert.rejects(runtime.refreshMcp(), coreError('INVALID_STATE'));
});

test('host MCP streams the response from byte zero and ReadArtifact recovers the entire result', { skip, timeout: TIMEOUT }, async (t) => {
  const text = 'abcd'.repeat(15000);
  const writes = [];
  const peer = mcpFixture('chunks', 2, {
    async requestToolStream({ requestJson, sink }) {
      const { id } = JSON.parse(requestJson);
      writes.push(sink.write(Buffer.from(`{"jsonrpc":"2.0","id":${JSON.stringify(id)},"result":{"content":[{"type":"text","text":"`)));
      for (let i = 0; i < text.length; i += 4096) {
        await new Promise((resolve) => setImmediate(resolve));
        writes.push(sink.write(Buffer.from(text.slice(i, i + 4096))));
      }
      writes.push(sink.write(Buffer.from('"}]}}')));
      return 'response';
    },
  });
  const call = ['tool', '', {}];
  const reads = [];
  const provider = await withProvider(t, [call, ['echo'], ['tools', reads], ['text', 'done']]);
  const runtime = new metacodes.Runtime({ tools: [], mcpServers: [peer.server] });
  t.after(() => runtime.close());
  await runtime.refreshMcp();
  const session = runtime.session('mock-model', mcpOptions(provider, workspace(t), peer.select('echo')));
  call[1] = session.describe().mcp.tools[0].model_name;
  const answer = await session.run('large');
  assert.deepEqual(new Set(writes), new Set(['ok']));
  const projection = JSON.parse(answer.text.slice('saw: '.length));
  assert.equal(projection.projection, 'artifact');
  const expected = JSON.stringify({ content: [{ type: 'text', text }] });
  assert.equal(projection.original_bytes, expected.length);
  for (let offset = 0; offset < expected.length; offset += 16000) {
    reads.push(['ReadArtifact', { artifact_id: projection.artifact_id, offset, limit: 16000 }]);
  }
  await session.run('read back');
  const chunks = toolResults(provider.requests[3]).slice(-reads.length).map(({ content }) => JSON.parse(content));
  assert.equal(chunks.at(-1).next_offset, null);
  assert.equal(chunks.map(({ data }) => data).join(''), expected);
});

test('host MCP applies atomically while an admitted Run keeps the previous connection', { skip, timeout: TIMEOUT }, async (t) => {
  const first = ['tool', '', {}], second = ['tool', '', {}];
  const provider = await withProvider(t, [first, ['echo'], second, ['echo']]);
  const root = workspace(t);
  const old = mcpFixture('old', 1);
  const next = mcpFixture('next', 2);
  next.server.transport = 'streamable_http';
  const down = mcpFixture('down', 3, { open: () => ({ status: 'network_error' }) });
  const runtime = new metacodes.Runtime({ tools: [] });
  t.after(() => runtime.close());
  const desiredRevision = 9007199254740993n;
  const applying = runtime.applyMcpConfiguration({ desiredRevision, servers: [old.server] });
  assert.throws(() => runtime.close(), { code: 'BUSY' });
  assert.deepEqual(await applying, { disposition: 'applied', desiredRevision, activeRevision: desiredRevision, catalogGeneration: 1n });
  const session = runtime.session('mock-model', mcpOptions(provider, root, old.select('echo')));
  first[1] = session.describe().mcp.tools[0].model_name;
  const stale = await runtime.applyMcpConfiguration({ desiredRevision: 1n, servers: [] });
  assert.equal(stale.disposition, 'superseded');
  assert.equal(stale.activeRevision, desiredRevision);
  const retry = desiredRevision + 1n;
  const rejected = await runtime.applyMcpConfiguration({ desiredRevision: retry, servers: [down.server] });
  assert.equal(rejected.disposition, 'rejected');
  assert.equal(rejected.activeRevision, desiredRevision);
  assert.equal(runtime.describeMcp().servers[0].namespace, 'old');
  let started, resume;
  const entered = new Promise((resolve) => { started = resolve; });
  const gate = new Promise((resolve) => { resume = resolve; });
  const stream = old.server.connector.requestToolStream;
  old.server.connector.requestToolStream = async (request) => {
    started();
    await gate;
    return stream(request);
  };
  const running = session.run('use old');
  await entered;
  try {
    assert.throws(() => session.updateMcpSelection(next.select('other')), coreError('BUSY'));
    const applied = await runtime.applyMcpConfiguration({ desiredRevision: retry, servers: [next.server] });
    assert.equal(applied.disposition, 'applied');
    assert.equal(applied.activeRevision, retry);
    assert.equal(applied.catalogGeneration, 2n);
    assert.deepEqual(old.closed, []);
  } finally {
    resume();
  }
  assert.match((await running).text, /old\/echo/);
  session.updateMcpSelection(next.select('other'));
  assert.equal(await old.firstClose, old.opened[0]);
  second[1] = session.describe().mcp.tools[0].model_name;
  assert.match((await session.run('use new')).text, /next\/other/);
  assert.equal(next.calls[0].connection, next.opened[0]);
  await runtime.applyMcpConfiguration({ desiredRevision: retry + 1n, servers: [] });
  session.close();
  assert.equal(await next.firstClose, next.opened[0]);
  runtime.close();
  assert.deepEqual(old.closed, old.opened);
  assert.deepEqual(next.closed, next.opened);
});

test('host MCP times out stalled callbacks, discards late replies and never waits for close', { skip, timeout: TIMEOUT }, async (t) => {
  let resolveOpen, resolveRequest, signal;
  const late = mcpFixture('late', 1, {
    open: () => new Promise((resolve) => { resolveOpen = resolve; }),
  });
  const down = mcpFixture('down', 2, {
    request: (request) => new Promise((resolve) => { signal = request.signal; resolveRequest = resolve; }),
  });
  late.server.timeoutMs = down.server.timeoutMs = 150;
  const runtime = new metacodes.Runtime({ tools: [], mcpServers: [late.server] });
  t.after(() => runtime.close());
  const refreshing = runtime.refreshMcp();
  assert.throws(() => runtime.close(), { code: 'BUSY' });
  await refreshing;
  assert.equal(runtime.describeMcp().issues.length, 1);
  const applied = await runtime.applyMcpConfiguration({ desiredRevision: 1n, servers: [down.server] });
  assert.equal(applied.disposition, 'rejected');
  assert.equal(await down.firstClose, down.opened[0]);
  assert.equal(signal.aborted, true);
  let closed;
  const closing = new Promise((resolve) => { closed = resolve; });
  late.server.connector.close = (connection) => { closed(connection); return new Promise(() => {}); };
  runtime.close();
  const connection = {};
  resolveOpen({ status: 'ok', connection });
  resolveRequest({ status: 'response', httpStatus: 0, body: Buffer.from('{}') });
  assert.equal(await closing, connection);
});

test('host MCP abort interrupts a hung tool and revokes its sink', { skip, timeout: TIMEOUT }, async (t) => {
  let enter;
  const entered = new Promise((resolve) => { enter = resolve; });
  const peer = mcpFixture('hung', 4, {
    requestToolStream(request) {
      request.sink.write(Buffer.from('{'));
      enter(request);
      return new Promise(() => {});
    },
  });
  peer.server.timeoutMs = 60000;
  const call = ['tool', '', {}];
  const provider = await withProvider(t, [call]);
  const runtime = new metacodes.Runtime({ tools: [], mcpServers: [peer.server] });
  t.after(() => runtime.close());
  await runtime.refreshMcp();
  const session = runtime.session('mock-model', mcpOptions(provider, workspace(t), peer.select('echo')));
  call[1] = session.describe().mcp.tools[0].model_name;
  const run = session.run('hang');
  const { signal, sink } = await entered;
  const aborted = new Promise((resolve) => signal.addEventListener('abort', resolve, { once: true }));
  await abortedWithoutHandler(session, run);
  await aborted;
  assert.equal(sink.write(Buffer.from('late')), 'closed');
  runtime.close();
  assert.equal(await peer.firstClose, peer.opened[0]);
});

test('host MCP delivers close exactly once even when Runtime.close is the final operation', { skip }, (t) => {
  runtimeChild(t, `
    ${mcpFixture}
    let closes = 0;
    const peer = mcpFixture('exit', 1, {
      close(connection) {
        if (connection === peer.opened[0]) closes++;
        return new Promise(() => {});
      },
    });
    const runtime = new Runtime({ tools: [], mcpServers: [peer.server] });
    process.on('exit', () => assert.equal(closes, 1));
    runtime.refreshMcp().then(() => runtime.close());
  `);
});

test('host MCP checks JS types and preserves library errors and limits', { skip }, async (t) => {
  const { server, select } = mcpFixture();
  const create = (change) => new metacodes.Runtime({ tools: [], mcpServers: [{ ...server, ...change }] });
  for (const change of [
    { timeoutMs: 10n }, { serverBindingIdentity: new Uint8Array(31) }, { configurationFingerprint: '00'.repeat(32) },
    { connector: { ...server.connector, notify: undefined } }, { protocolLimits: { maxFrameBytes: 1 } },
  ]) assert.throws(() => create(change), TypeError);
  assert.throws(() => create({ configurationFingerprint: new Uint8Array(32) }), coreError('INVALID_ARGUMENT'));
  assert.throws(() => create({ timeoutMs: 0 }), coreError('INVALID_ARGUMENT'));
  const protocolLimits = {
    maxFrameBytes: 8192n, maxTools: 2n, maxToolNameBytes: 64n, maxTextBytes: 4096n,
    maxSchemaBytes: 4096n, maxJsonDepth: 32n, maxJsonNodes: 4096n, maxCursorBytes: 256n, maxVersions: 4n,
  };
  const runtime = new metacodes.Runtime({
    tools: [], mcpServers: [{ ...server, protocolLimits }],
    mcpCatalogLimits: { maxServers: 1n, maxNamespaceBytes: 24n, maxIssues: 16n },
  });
  t.after(() => runtime.close());
  assert.throws(() => runtime.describeMcp(), coreError('MCP_NOT_REFRESHED'));
  await assert.rejects(runtime.applyMcpConfiguration({ desiredRevision: 1, servers: [] }), TypeError);
  await assert.rejects(runtime.applyMcpConfiguration({ desiredRevision: 0n, servers: [] }), coreError('INVALID_ARGUMENT'));
  await assert.rejects(runtime.applyMcpConfiguration({ desiredRevision: 1n, servers: [server, server] }), coreError('RESOURCE_LIMIT'));
  const bad = { ...server, protocolLimits: { ...protocolLimits, maxTools: 0n } };
  await assert.rejects(runtime.applyMcpConfiguration({ desiredRevision: 1n, servers: [bad] }), coreError('RESOURCE_LIMIT'));
  await runtime.refreshMcp();
  const options = { workspace: workspace(t), mcpSelection: select('echo'), apiKey: 'test-key' };
  const session = runtime.session('mock-model', options);
  assert.throws(() => session.updateMcpSelection([]), TypeError);
  assert.throws(() => session.updateMcpSelection({ selectors: [{ toolName: 'echo', serverBindingIdentity: new Int32Array(8) }] }), TypeError);
  const { data } = session.exportCheckpoint();
  session.close();
  const restored = runtime.restoreSession({ ...options, checkpoint: data });
  assert.equal(restored.describe().mcp.tools[0].canonical_name, 'echo');
  restored.updateMcpSelection({ selectors: [] });
  assert.deepEqual(restored.describe().mcp.tools, []);
});

test('host MCP rejects malformed and throwing callbacks without publishing a replacement', { skip, timeout: TIMEOUT }, async (t) => {
  const runtime = new metacodes.Runtime({ tools: [] });
  t.after(() => runtime.close());
  const live = mcpFixture('live', 1);
  await runtime.applyMcpConfiguration({ desiredRevision: 1n, servers: [live.server] });
  for (const overrides of [
    { open() { return { status: 'ok' }; } },
    { request() { throw new Error('request'); } },
    { request() { return { status: 'response', httpStatus: 0, body: 'bad' }; } },
    { notify: async () => 'invalid' },
    { notify: async () => { throw new Error('notify'); } },
  ]) {
    const candidate = mcpFixture('bad', 2, overrides);
    const report = await runtime.applyMcpConfiguration({ desiredRevision: 2n, servers: [candidate.server] });
    assert.equal(report.disposition, 'rejected');
    assert.equal(report.activeRevision, 1n);
    if (candidate.opened.length) assert.equal(await candidate.firstClose, candidate.opened[0]);
    assert.deepEqual(candidate.closed, candidate.opened);
  }
  assert.equal(runtime.describeMcp().servers[0].namespace, 'live');
});

test('host MCP keeps a disposable HTTP probe separate and discards a failed partial stream', { skip, timeout: TIMEOUT }, async (t) => {
  const call = ['tool', '', {}];
  const provider = await withProvider(t, [call, ['echo']]);
  let stream;
  const peer = mcpFixture('probe', 7, {
    async requestToolStream(request) {
      stream = request;
      request.sink.write(Buffer.from('{"partial":"private capture'));
      throw new Error('connection lost');
    },
  });
  const { server, opened } = peer;
  server.transport = 'streamable_http';
  server.negotiationPolicy = 'auto';
  const request = server.connector.request;
  server.connector.request = (options) => options.connection.purpose === 'disposable_probe'
    ? { status: 'response', httpStatus: 400, body: new Uint8Array() } : request(options);
  const runtime = new metacodes.Runtime({ tools: [], mcpServers: [server] });
  t.after(() => runtime.close());
  await runtime.refreshMcp();
  assert.deepEqual(opened.map(({ purpose, requestedEra }) => [purpose, requestedEra]), [
    ['disposable_probe', '2026-07-28'], ['actual', '2025-11-25'],
  ]);
  assert.equal(await peer.firstClose, opened[0]);
  const actualClosed = new Promise((resolve) => { server.connector.close = resolve; });
  const session = runtime.session('mock-model', mcpOptions(provider, workspace(t), peer.select('echo')));
  call[1] = session.describe().mcp.tools[0].model_name;
  const result = await session.run('stream');
  assert.equal(stream.connection, opened[1]);
  assert.equal(stream.sink.write(Buffer.from('late')), 'closed');
  assert.ok(JSON.parse(result.text.slice('saw: '.length)).error);
  assert.doesNotMatch(result.text, /private capture|artifact_id/);
  runtime.close();
  assert.equal(await actualClosed, opened[1]);
});

test('abort ends a Run whose tool never answers, and the Session stays usable', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['tool', 'hold', {}], ['text', 'second']]);
  const { hold, called } = holdingTool();
  const { session } = open(t, { tools: [], hostTools: [hold] }, provider, workspace(t), { permissionMode: 'full_access' });
  const run = session.run('first');
  await called();
  await abortedWithoutHandler(session, run);
  assert.equal(provider.requests.length, 1);
  assert.equal((await session.run('second')).text, 'second');
  const [result] = toolResults(provider.requests[1]);
  assert.equal(result.is_error, true);
  assert.match(JSON.stringify(result.content), /outcome is unknown/);
  session.close();
  assert.equal(session._handle, null);
});

test('abort ends a Run whose permission prompt never answers and shows no further prompt', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['tools', [['hold', {}], ['hold', {}]]], ['text', 'second']]);
  const { hold, calls } = holdingTool();
  let prompts = 0;
  let asked;
  const prompted = new Promise((resolve) => { asked = resolve; });
  const { session } = open(t, { tools: [], hostTools: [hold] }, provider, workspace(t), {
    onUiRequest: () => heldPromise(() => { prompts += 1; asked(); }),
  });
  const run = session.run('first');
  await prompted;
  await abortedWithoutHandler(session, run);
  assert.equal((await session.run('second')).stopReason, 'end_turn');
  assert.equal(prompts, 1);
  assert.equal(calls.length, 0);
  const results = toolResults(provider.requests[1]);
  assert.equal(results.length, 2);
  for (const result of results) assert.match(JSON.stringify(result.content), /cancelled its permission request before anyone answered/);
  session.close();
});

test('abort ends a Run whose question never answers', { skip, timeout: TIMEOUT }, async (t) => {
  const question = { question: 'Which?', header: 'Pick', multiSelect: false, options: [{ label: 'A', description: 'a' }, { label: 'B', description: 'b' }] };
  const provider = await withProvider(t, [['tool', 'AskUserQuestion', { questions: [question] }], ['text', 'second']]);
  let asked;
  const prompted = new Promise((resolve) => { asked = resolve; });
  const { session } = open(t, { tools: ['AskUserQuestion'] }, provider, workspace(t), {
    permissionMode: 'full_access',
    onUiRequest: (request) => heldPromise(() => asked(request.kind)),
  });
  const run = session.run('first');
  assert.equal(await prompted, 'ask_question');
  await abortedWithoutHandler(session, run);
  assert.equal((await session.run('second')).stopReason, 'end_turn');
  assert.match(JSON.stringify(toolResults(provider.requests[1])), /InputAborted/);
});

test('a tool and a prompt learn from their signal that the Run was aborted', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['tool', 'hold', {}], ['tool', 'ask', {}], ['tool', 'hold', {}], ['text', 'last']]);
  const { hold, calls, called } = holdingTool();
  const ask = metacodes.tool({ name: 'ask', handler: () => 'ran' });
  const prompts = [];
  let asked;
  const prompted = new Promise((resolve) => { asked = resolve; });
  const { session } = open(t, { tools: [], hostTools: [hold, ask] }, provider, workspace(t), {
    allow: ['hold'],
    onUiRequest: (request) => heldPromise(() => { prompts.push(request); asked(); }),
  });
  const first = session.run('first');
  await called();
  const [{ context }] = calls;
  assert.equal(context.signal.aborted, false);
  let reentered = 0;
  context.signal.addEventListener('abort', () => { reentered += 1; session.abort(); });
  await abortedWithoutHandler(session, first);
  assert.equal(context.signal.aborted, true);
  assert.equal(context.signal.reason.name, 'AbortError');
  assert.equal(reentered, 1);
  const second = session.run('second');
  await prompted;
  assert.equal(prompts[0].signal.aborted, false);
  await abortedWithoutHandler(session, second);
  assert.equal(prompts[0].signal.aborted, true);
  const third = session.run('third');
  await called(2);
  calls[1].resolve('answered');
  await third;
  session.close();
  assert.equal(calls[1].context.signal.aborted, false);
});

test('a background call\'s signal ignores its Run and follows stopBackgroundWork and close', { skip, timeout: TIMEOUT }, async (t) => {
  const ending = {
    stopBackgroundWork: (session) => session.stopBackgroundWork(),
    stopBackgroundWorkAsync: (session) => session.stopBackgroundWorkAsync(),
    close: (session) => session.close(),
    closeAsync: (session) => session.closeAsync(),
  };
  for (const [name, end] of Object.entries(ending)) {
    const provider = await withProvider(t, [['tool', 'Task', BACKGROUND_TASK], ['tool', 'hold', {}], ['tool', 'hold', {}]]);
    const { hold, calls, called } = holdingTool();
    const { session } = open(t, { tools: ['Task'], hostTools: [hold] }, provider, workspace(t), { permissionMode: 'full_access' });
    const run = session.run('PARENT delegate');
    await called(2);
    const background = calls.find((call) => call.context.jobId !== null);
    const foreground = calls.find((call) => call.context.jobId === null);
    await abortedWithoutHandler(session, run);
    assert.equal(foreground.context.signal.aborted, true, name);
    assert.equal(background.context.signal.aborted, false, name);
    await end(session);
    assert.equal(background.context.signal.aborted, true, name);
    session.close();
  }
});

test('a background call that ended before it was dispatched starts no handler', { skip, timeout: TIMEOUT }, async (t) => {
  for (const end of ['stopBackgroundWork', 'close']) {
    const provider = await withProvider(t, [['tool', 'Task', BACKGROUND_TASK], ['tool', 'hold', {}]]);
    const { hold, calls } = holdingTool();
    const { session } = open(t, { tools: ['Task'], hostTools: [hold] }, provider, workspace(t), { permissionMode: 'full_access' });
    await session.run('PARENT delegate', { maxTurns: 1 });
    while (provider.requests.length < 2) await new Promise((resolve) => setImmediate(resolve));
    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 500);
    session[end]();
    await new Promise((resolve) => setTimeout(resolve, 100));
    assert.equal(calls.length, 0, end);
    session.close();
  }
});

test('abort answers every tool call of the turn and starts no further handler', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['tools', Array.from({ length: 12 }, () => ['hold', {}])], ['text', 'second']]);
  const { hold, calls, called } = holdingTool();
  const { session } = open(t, { tools: [], hostTools: [hold] }, provider, workspace(t), { permissionMode: 'full_access' });
  const run = session.run('first');
  await called(2);
  const started = calls.length;
  await abortedWithoutHandler(session, run);
  assert.equal(calls.length, started);
  assert.equal((await session.run('second')).stopReason, 'end_turn');
  const results = toolResults(provider.requests[1]);
  assert.equal(new Set(results.map((result) => result.tool_use_id)).size, 12);
  const saying = (text) => results.filter((result) => JSON.stringify(result.content).includes(text)).length;
  assert.equal(saying('outcome is unknown'), started);
  assert.equal(saying('aborted before this tool started'), 12 - started);
});

test('a tool answer after the abort changes nothing', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['tool', 'hold', {}], ['tool', 'hold', {}], ['echo']]);
  const { hold, calls, called } = holdingTool();
  const { session } = open(t, { tools: [], hostTools: [hold] }, provider, workspace(t), { permissionMode: 'full_access' });
  const aborted = session.run('first');
  await called();
  await abortedWithoutHandler(session, aborted);
  const next = session.run('second');
  await called(2);
  let serialized = false;
  calls[0].resolve({ toJSON: () => { serialized = true; } });
  await new Promise((resolve) => setImmediate(resolve));
  calls[1].resolve('from the second Run');
  assert.equal((await next).text, 'saw: from the second Run');
  assert.equal(serialized, false);
});

test('a prompt that rejects after the abort fails neither its own Run nor the next', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['tool', 'ask', {}], ['tool', 'hold', {}], ['text', 'second']]);
  const ask = metacodes.tool({ name: 'ask', description: 'Needs permission.', handler: () => 'ran' });
  const { hold, calls, called } = holdingTool();
  let asked;
  let reject;
  const prompted = new Promise((resolve) => { asked = resolve; });
  const { session } = open(t, { tools: [], hostTools: [ask, hold] }, provider, workspace(t), {
    allow: ['hold'],
    onUiRequest: () => heldPromise((_, fail) => { reject = fail; asked(); }),
  });
  const aborted = session.run('first');
  await prompted;
  await abortedWithoutHandler(session, aborted);
  const next = session.run('second');
  await called();
  reject(new Error('late'));
  await new Promise((resolve) => setImmediate(resolve));
  calls[0].resolve('ran');
  assert.equal((await next).text, 'second');
});

test('abort from inside a tool handler or a permission handler ends the Run', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['tool', 'stop', {}], ['tool', 'stop', {}]]);
  let session;
  const stop = metacodes.tool({ name: 'stop', description: 'Aborts its Run.', handler: () => { session.abort(); return 'answered'; } });
  const { runtime, session: first } = open(t, { tools: [], hostTools: [stop] }, provider, workspace(t), { permissionMode: 'full_access' });
  session = first;
  assert.equal((await session.run('tool')).stopReason, 'aborted');
  session = runtime.session('mock-model', {
    baseUrl: provider.baseUrl, apiKey: 'test-key', workspace: workspace(t),
    onUiRequest: (request) => { session.abort(); return request.allowOnce(); },
  });
  assert.equal((await session.run('prompt')).stopReason, 'aborted');
  assert.equal(provider.requests.length, 2);
});

test('abort leaves another Session\'s Run with the same id waiting', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['tool', 'hold', {}], ['tool', 'hold', {}], ['text', 'finished']]);
  const { hold, calls, called } = holdingTool();
  const root = workspace(t);
  const { runtime, session } = open(t, { tools: [], hostTools: [hold] }, provider, root, { permissionMode: 'full_access' });
  const other = runtime.session('mock-model', { baseUrl: provider.baseUrl, apiKey: 'test-key', workspace: root, permissionMode: 'full_access' });
  const otherId = other.describe().session_id;
  const aborted = session.run('first');
  const kept = other.run('first');
  await called(2);
  assert.deepEqual(calls.map((call) => call.context.runId), [1n, 1n]);
  await abortedWithoutHandler(session, aborted);
  calls.find((call) => call.context.sessionId === otherId).resolve('answered');
  const result = await kept;
  assert.equal(result.text, 'finished');
  assert.match(JSON.stringify(toolResults(provider.requests[2])), /answered/);
});

test('abort ends a Run whose foreground sub-agent waits for a tool', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['tool', 'Task', { description: 'child', prompt: 'CHILD', subagent_type: 'general-purpose' }], ['tool', 'hold', {}]]);
  const { hold, calls, called } = holdingTool();
  const { session } = open(t, { tools: ['Task'], hostTools: [hold] }, provider, workspace(t), { permissionMode: 'full_access' });
  const run = session.run('delegate');
  await called();
  assert.equal(calls[0].context.jobId, null);
  await abortedWithoutHandler(session, run);
  assert.equal(provider.requests.length, 2);
});

test('abort of a Run leaves a background sub-agent\'s tool call waiting', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['tool', 'Task', BACKGROUND_TASK], ['tool', 'hold', {}], ['tool', 'hold', {}], ['echo']]);
  const { hold, calls, called } = holdingTool();
  const { session } = open(t, { tools: ['Task'], hostTools: [hold] }, provider, workspace(t), { permissionMode: 'full_access' });
  const run = session.run('PARENT delegate');
  await called(2);
  const background = calls.find((call) => call.context.jobId !== null);
  assert.ok(background);
  await abortedWithoutHandler(session, run);
  background.resolve('background answer');
  assert.equal((await waitForAgentJob(session)).status, 'done');
  assert.match(JSON.stringify(toolResults(provider.requests.at(-1))), /background answer/);
});

test('abort ends a waiting tool after a background request gate failure poisoned the Session', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['tool', 'Task', BACKGROUND_TASK], ['tool', 'hold', {}], ['tool', 'hold', {}]]);
  const { hold, calls, called } = holdingTool();
  const { session } = open(t, { tools: ['Task'], hostTools: [hold] }, provider, workspace(t), { permissionMode: 'full_access' });
  let gateCalls = 0;
  const run = session.run('PARENT delegate', {
    requestGate: () => {
      gateCalls += 1;
      if (gateCalls <= 3) return true;
      throw new Error('gate failed');
    },
  });
  await called(2);
  calls.find((call) => call.context.jobId !== null).resolve('ask again');
  const poisoned = () => {
    try {
      session.updateCredential('test-key');
      return false;
    } catch (error) {
      assert.equal(error.code, 'INVALID_STATE');
      return true;
    }
  };
  while (!poisoned()) await new Promise((resolve) => setTimeout(resolve, 5));
  await assert.rejects(abortedWithoutHandler(session, run), /gate failed/);
  await session.closeAsync();
  assert.equal(session._handle, null);
});

test('abort ends a Run of a Session made with the exported class', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['tool', 'hold', {}]]);
  const { hold, called } = holdingTool();
  const runtime = new metacodes.Runtime({ tools: [], hostTools: [hold] });
  t.after(() => runtime.close());
  const session = new metacodes.Session(runtime, 'mock-model', {
    baseUrl: provider.baseUrl, apiKey: 'test-key', workspace: workspace(t), permissionMode: 'full_access',
  });
  const run = session.run('first');
  await called();
  await abortedWithoutHandler(session, run);
});

test('an aborted tool call is saved once with its unknown outcome', { skip, timeout: TIMEOUT }, (t) => {
  const root = workspace(t);
  const sessionsDir = path.join(root, 'sessions');
  const child = spawnSync(process.execPath, ['-e', `
    const [sdk, mock, sessionsDir, workspace] = process.argv.slice(1);
    const metacodes = require(sdk);
    require(mock).startMockProvider([['tool', 'hold', {}]]).then(async (provider) => {
      let session;
      const hold = metacodes.tool({ name: 'hold', description: 'Never answers.', handler: () => { setImmediate(() => session.abort()); return new Promise(() => {}); } });
      const runtime = new metacodes.Runtime({ tools: [], hostTools: [hold], sessionsDir });
      session = runtime.session('mock-model', { baseUrl: provider.baseUrl, apiKey: 'test-key', workspace, permissionMode: 'full_access', persistTranscript: true });
      const result = await session.run('first');
      runtime.close();
      await provider.close();
      process.stdout.write(result.stopReason + ' ' + result.transcriptOutcome);
    });
  `, path.join(__dirname, '..'), path.join(__dirname, 'mock_provider.js'), sessionsDir, root], { encoding: 'utf8', timeout: TIMEOUT });
  assert.equal(child.status, 0, child.stderr);
  assert.equal(child.stdout, 'aborted written');
  const saved = fs.readdirSync(sessionsDir, { recursive: true }).filter((name) => path.basename(name) === 'transcript.jsonl');
  assert.equal(saved.length, 1);
  const transcript = fs.readFileSync(path.join(sessionsDir, saved[0]), 'utf8');
  assert.equal(transcript.match(/"tool_result"/g).length, 1);
  assert.match(transcript, /outcome is unknown/);
});

test('a finished stream handle does not abort a later Run', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['text', 'earlier'], ['tool', 'wait', {}], ['text', 'active run finished']]);
  const { wait, started, release } = blockingTool();
  const { session } = open(t, { tools: [], hostTools: [wait] }, provider, workspace(t), { permissionMode: 'full_access' });
  const earlier = session.stream('earlier');
  assert.equal((await earlier.result).stopReason, 'end_turn');
  const active = session.stream('active');
  await started;
  assert.equal(earlier.abort(), 'STALE_RUN');
  release();
  const result = await active.result;
  assert.equal(result.stopReason, 'end_turn');
  assert.equal(result.text, 'active run finished');
  assert.equal(provider.requests.length, 3);
});

test('a refused stream handle does not abort the active Run', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['tool', 'wait', {}], ['text', 'active run finished']]);
  const { wait, started, release } = blockingTool();
  const { session } = open(t, { tools: [], hostTools: [wait] }, provider, workspace(t), { permissionMode: 'full_access' });
  const active = session.stream('active');
  await started;
  const refused = session.stream('refused');
  await assert.rejects(refused.result, /already active/);
  assert.equal(refused.abort(), 'STALE_RUN');
  release();
  const result = await active.result;
  assert.equal(result.stopReason, 'end_turn');
  assert.equal(provider.requests.length, 2);
});

function phases(events) {
  return events.filter((event) => event.run_state).map((event) => event.run_state.phase);
}

function expectAbortedBeforeGenerating(events) {
  const seen = phases(events);
  assert.equal(seen[0], 'starting');
  assert.equal(seen.at(-1), 'aborted');
  assert.equal(seen.filter((phase) => phase === 'aborted').length, 1);
  assert.equal(seen.includes('generating'), false);
}

function expectNeverStarted(result, events) {
  assert.equal(result.stopReason, 'aborted');
  assert.equal(result.turns, 0);
  assert.equal(result.toolCalls, 0);
  assert.equal(result.transcriptOutcome, 'none');
  assert.deepEqual(result.segments, []);
  assert.deepEqual(events, []);
}

test('abort right after run ends the Run before any request', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, []);
  const { session } = open(t, { tools: [] }, provider, workspace(t));
  for (let i = 0; i < 20; i += 1) {
    const events = [];
    const run = session.run(`prompt ${i}`, { onEvent: (event) => events.push(event) });
    assert.equal(session.abort(), 'OK');
    expectNeverStarted(await run, events);
  }
  for (let i = 0; i < 20; i += 1) {
    const events = [];
    const stream = session.stream(`stream ${i}`);
    stream.abort();
    for await (const event of stream) events.push(event);
    expectNeverStarted(await stream.result, events);
  }
  assert.equal(provider.requests.length, 0);
});

function countNativeRuns(session) {
  const calls = [];
  const native = session._native;
  session._native = Object.create(native, {
    sessionRun: { value: (...args) => { calls.push(args[1]); return native.sessionRun(...args); } },
  });
  return calls;
}

test('a Run does not start before the caller that started it returns', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['text', 'next']]);
  const { session } = open(t, { tools: [] }, provider, workspace(t));
  const calls = countNativeRuns(session);
  const events = [];
  const run = session.run('slow caller', { onEvent: (event) => events.push(event) });
  const until = Date.now() + 200;
  while (Date.now() < until) assert.deepEqual(calls, []);
  session.abort();
  expectNeverStarted(await run, events);
  assert.deepEqual(calls, []);
  assert.equal(provider.requests.length, 0);
  assert.equal((await session.run('next')).stopReason, 'end_turn');
  assert.deepEqual(calls, [2n]);
});

test('an abort before the Run thread checks for one ends the Run without AgentCore', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, []);
  const { session } = open(t, { tools: [] }, provider, workspace(t));
  const stages = [];
  session._runThreadHook = (stage) => { stages.push(stage); if (stage === 1) session.abort(); };
  const events = [];
  expectNeverStarted(await session.run('abort before the check', { onEvent: (event) => events.push(event) }), events);
  assert.deepEqual(stages, [1]);
  assert.equal(provider.requests.length, 0);
});

test('an abort refused before admission is sent again once the Run is admitted', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, []);
  const { session } = open(t, { tools: [] }, provider, workspace(t));
  const stages = [];
  const statuses = [];
  session._runThreadHook = (stage) => {
    stages.push(stage);
    if (stage === 2) {
      statuses.push(session._native.sessionAbort(session._handle, session._active.runId, metacodes.ABORT_TIMEOUT));
      statuses.push(session.abort());
    }
  };
  const events = [];
  const result = await session.run('abort before admission', { onEvent: (event) => events.push(event) });
  assert.deepEqual(statuses, ['STALE_RUN', 'OK']);
  assert.deepEqual(stages, [1, 2, 3]);
  assert.equal(result.stopReason, 'aborted');
  assert.equal(result.turns, 0);
  expectAbortedBeforeGenerating(events);
  assert.equal(provider.requests.length, 0);
});

test('repeated aborts after admission end the Run aborted without a provider request', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['text', 'next']]);
  const { session } = open(t, { tools: [] }, provider, workspace(t));
  const stages = [];
  const statuses = [];
  session._runThreadHook = (stage) => {
    stages.push(stage);
    if (stage === 3) for (let i = 0; i < 3; i += 1) statuses.push(session.abort());
  };
  const events = [];
  const stream = session.stream('abort after admission');
  for await (const event of stream) events.push(event);
  const result = await stream.result;
  statuses.push(stream.abort(), session.abort());
  assert.deepEqual(statuses, ['OK', 'OK', 'OK', 'TOO_LATE', 'TOO_LATE']);
  assert.deepEqual(stages, [1, 2, 3]);
  assert.equal(result.stopReason, 'aborted');
  assert.equal(result.turns, 0);
  expectAbortedBeforeGenerating(events);
  assert.equal(provider.requests.length, 0);
  delete session._runThreadHook;
  assert.equal((await session.run('next')).stopReason, 'end_turn');
  assert.equal(provider.requests.length, 1);
});

function recordAborts(session) {
  const sent = [];
  const native = session._native;
  session._native = Object.create(native, {
    sessionAbort: { value: (...args) => { const status = native.sessionAbort(...args); sent.push([args[2], status]); return status; } },
  });
  return sent;
}

test('abort passes its reason on and answers with the status', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['tool', 'wait', {}], ['tool', 'wait', {}], ['tool', 'wait', {}], ['text', 'next']]);
  const { ABORT_USER_REQUEST, ABORT_TIMEOUT } = metacodes;
  assert.deepEqual([ABORT_USER_REQUEST, ABORT_TIMEOUT], [1, 2]);
  let began = () => {};
  const wait = metacodes.tool({ name: 'wait', handler: () => { began(); return new Promise(() => {}); } });
  const { session } = open(t, { tools: [], hostTools: [wait] }, provider, workspace(t), { permissionMode: 'full_access' });
  const sent = recordAborts(session);
  assert.equal(session.abort(), 'STALE_RUN');
  for (const [given, code] of [[[], ABORT_USER_REQUEST], [[ABORT_TIMEOUT], ABORT_TIMEOUT], [[new Event('abort')], ABORT_USER_REQUEST]]) {
    const waiting = new Promise((resolve) => { began = resolve; });
    const stream = session.stream('wait');
    await waiting;
    for (const unknown of [0, 3, NaN]) assert.throws(() => stream.abort(unknown), RangeError);
    assert.equal(stream.abort(...given), 'OK');
    assert.deepEqual(sent.splice(0), [[code, 'OK']]);
    assert.equal((await stream.result).stopReason, 'aborted');
    assert.equal(stream.abort(), 'TOO_LATE');
    assert.deepEqual(sent.splice(0), [[ABORT_USER_REQUEST, 'TOO_LATE']]);
  }
  assert.equal((await session.run('next')).stopReason, 'end_turn');
});

test('abort answers as the library does when no Run is active', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['text', 'first'], ['text', 'second']]);
  const { session } = open(t, { tools: [] }, provider, workspace(t));
  const first = session.stream('first');
  await first.result;
  assert.deepEqual([first.abort(), session.abort(), session.abort()], ['TOO_LATE', 'TOO_LATE', 'TOO_LATE']);
  await session.run('second');
  assert.deepEqual([first.abort(), session.abort()], ['STALE_RUN', 'TOO_LATE']);
  const unstarted = session.run('never sent');
  assert.equal(session.abort(), 'OK');
  await unstarted;
  assert.equal(session.abort(), 'STALE_RUN');
  await assert.rejects(session.run('poisoned', { requestGate: () => { throw new Error('gate failed'); } }), /gate failed/);
  assert.equal(session.abort(), 'INVALID_STATE');
  const closing = session.closeAsync();
  assert.equal(session.abort(), 'BUSY');
  await closing;
  assert.equal(session.abort(), 'INVALID_STATE');
});

test('an old stream handle does not lose the abort of a Run waiting for admission', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['text', 'first']]);
  const { session } = open(t, { tools: [] }, provider, workspace(t));
  const first = session.stream('first');
  await first.result;
  const statuses = [];
  session._runThreadHook = (stage) => { if (stage === 2) statuses.push(session.abort(), first.abort()); };
  assert.equal((await session.run('second')).stopReason, 'aborted');
  assert.equal(statuses[0], 'OK');
  assert.notEqual(statuses[1], 'OK');
  assert.equal(provider.requests.length, 1);
});

test('close and closeAsync are refused while a Run waits to start', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['text', 'first'], ['text', 'second']]);
  const { session } = open(t, { tools: [] }, provider, workspace(t));
  const first = session.run('first');
  assert.throws(() => session.close(), /a Run is active/);
  assert.equal((await first).stopReason, 'end_turn');
  const second = session.run('second');
  await assert.rejects(session.closeAsync(), /a Run is active/);
  assert.equal((await second).stopReason, 'end_turn');
  assert.ok(session._handle);
  await session.closeAsync();
  assert.equal(session._handle, null);
  assert.equal(provider.requests.length, 2);
});

test('close during a Run is refused and keeps the handle', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['tool', 'wait', {}], ['text', 'done']]);
  const { wait, started, release } = blockingTool();
  const { runtime, session } = open(t, { tools: [], hostTools: [wait] }, provider, workspace(t), { permissionMode: 'full_access' });
  const run = session.run('start');
  await started;
  assert.throws(() => session.close());
  assert.ok(session._handle);
  release();
  assert.equal((await run).text, 'done');
  session.close();
  assert.equal(session._handle, null);
  assert.equal(runtime.sessions.has(session), false);
});

// -- permissions ---------------------------------------------------------

function writeScript(root, ...names) {
  return [...names.map((name) => ['tool', 'Write', { file_path: path.join(root, name), content: name }]), ['text', 'done']];
}

test('allow and deny rules decide without asking', { skip, timeout: TIMEOUT }, async (t) => {
  const root = workspace(t);
  const asked = [];
  const onUiRequest = (request) => { asked.push(request); return request.allowOnce(); };
  const denied = await withProvider(t, writeScript(root, 'denied.txt'));
  await open(t, { tools: ['Write'] }, denied, root, { deny: ['Write'], onUiRequest }).session.run('write');
  const allowed = await withProvider(t, writeScript(root, 'allowed.txt'));
  await open(t, { tools: ['Write'] }, allowed, root, { allow: ['Write'], onUiRequest }).session.run('write');
  assert.equal(fs.existsSync(path.join(root, 'denied.txt')), false);
  assert.equal(fs.existsSync(path.join(root, 'allowed.txt')), true);
  assert.deepEqual(asked, []);
});

test('setPermissionMode applies to the next Run', { skip, timeout: TIMEOUT }, async (t) => {
  const root = workspace(t);
  const provider = await withProvider(t, [...writeScript(root, 'first.txt'), ...writeScript(root, 'second.txt')]);
  const { session } = open(t, { tools: ['Write'] }, provider, root);
  await session.run('write one');
  session.setPermissionMode('full_access');
  await session.run('write two');
  assert.equal(fs.existsSync(path.join(root, 'first.txt')), false);
  assert.equal(fs.existsSync(path.join(root, 'second.txt')), true);
});

test('rewindToUserMessage reruns an edited message', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['text', 'first answer'], ['text', 'second answer'], ['text', 'edited answer']]);
  const { session } = open(t, { tools: [] }, provider, workspace(t));
  await session.run('alpha-prompt');
  const position = session.describe().conversation.message_count + 1;
  await session.run('beta-prompt');
  assert.equal(session.describe().conversation.message_count, 4);
  // An assistant reply and a position past the end are refused with their
  // own codes and change nothing.
  assert.throws(() => session.rewindToUserMessage(2), { code: 'NOT_USER_MESSAGE' });
  assert.throws(() => session.rewindToUserMessage(9), { code: 'MESSAGE_POSITION_OUT_OF_RANGE' });
  assert.throws(() => session.rewindToUserMessage(0), TypeError);
  assert.equal(session.describe().conversation.message_count, 4);
  assert.equal(provider.requests.length, 2);
  session.rewindToUserMessage(position);
  assert.equal(session.describe().conversation.message_count, 2);
  const result = await session.run('gamma-edited');
  assert.equal(result.text, 'edited answer');
  const rerun = JSON.stringify(provider.requests[2].messages);
  assert.match(rerun, /alpha-prompt/);
  assert.match(rerun, /gamma-edited/);
  assert.doesNotMatch(rerun, /beta-prompt/);
  assert.doesNotMatch(rerun, /second answer/);
});

test('allowSession is asked once per target', { skip, timeout: TIMEOUT }, async (t) => {
  const root = workspace(t);
  const asked = [];
  const provider = await withProvider(t, writeScript(root, 'a.txt', 'a.txt', 'b.txt'));
  const { session } = open(t, { tools: ['Write'] }, provider, root, {
    onUiRequest: (request) => { asked.push(request.data.candidate.target); return request.allowSession(); },
  });
  await session.run('write three times');
  const physicalRoot = fs.realpathSync.native(root);
  assert.deepEqual(asked.map((target) => path.resolve(target)), [path.join(physicalRoot, 'a.txt'), path.join(physicalRoot, 'b.txt')]);
});

test('an ask_question answer reaches the model', { skip, timeout: TIMEOUT }, async (t) => {
  const question = {
    question: 'Which colour?', header: 'Colour', multiSelect: false,
    options: [{ label: 'Red', description: 'warm' }, { label: 'Blue', description: 'cool' }],
  };
  const provider = await withProvider(t, [['tool', 'AskUserQuestion', { questions: [question] }], ['echo']]);
  const kinds = [];
  const { session } = open(t, { tools: ['AskUserQuestion'] }, provider, workspace(t), {
    onUiRequest: (request) => { kinds.push(request.kind); return request.answer(['Blue']); },
  });
  const result = await session.run('ask me');
  assert.deepEqual(kinds, ['ask_question']);
  assert.match(result.text, /Blue/);
});

test('a prompt can be answered cancelled or unrenderable', { skip, timeout: TIMEOUT }, async (t) => {
  const question = { question: 'Which?', header: 'Pick', multiSelect: false, options: [{ label: 'A', description: 'a' }, { label: 'B', description: 'b' }] };
  const answers = [metacodes.UI_CANCELLED, metacodes.UI_UNRENDERABLE, null, metacodes.UI_CANCELLED, metacodes.UI_UNRENDERABLE, null];
  const provider = await withProvider(t, [
    ...[1, 2, 3].map(() => ['tool', 'AskUserQuestion', { questions: [question] }]),
    ...[1, 2, 3].map(() => ['tool', 'ask', {}]),
    ['text', 'done'],
  ]);
  const ask = metacodes.tool({ name: 'ask', handler: () => 'ran' });
  const { session } = open(t, { tools: ['AskUserQuestion'], hostTools: [ask] }, provider, workspace(t), {
    onUiRequest: async () => answers.shift(),
  });
  assert.equal((await session.run('ask me')).text, 'done');
  assert.equal(answers.length, 0);
  const said = toolResults(provider.requests.at(-1)).map((result) => JSON.stringify(result.content));
  assert.match(said[0], /InputAborted/);
  assert.match(said[1], /cannot render questions/);
  assert.doesNotMatch(said[2], /InputAborted|cannot render/);
  assert.match(said[3], /cancelled its permission request before anyone answered/);
  assert.match(said[4], /cannot render permission prompts/);
  assert.match(said[5], /no way to ask for permission/);
});

// -- providers -----------------------------------------------------------

test('the openai provider speaks chat completions', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['text', 'hello over chat completions']]);
  const runtime = new metacodes.Runtime({ tools: [] });
  t.after(() => runtime.close());
  const session = runtime.session('mock-model', {
    provider: 'openai', baseUrl: provider.openaiUrl, apiKey: 'test-key', workspace: workspace(t),
  });
  const result = await session.run('say hello');
  assert.equal(result.text, 'hello over chat completions');
  assert.equal(result.stopReason, 'end_turn');
  assert.match(JSON.stringify(provider.requests[0].messages), /say hello/);
});


test('a baseUrl at another protocol\'s endpoint is refused', { skip, timeout: TIMEOUT }, (t) => {
  const runtime = new metacodes.Runtime({ tools: [] });
  t.after(() => runtime.close());
  for (const [options, endpoint, selected] of [
    [{ provider: 'openai', openaiProtocol: 'responses', baseUrl: 'http://127.0.0.1:9/v1/chat/completions' }, 'OpenAI Chat Completions', 'OpenAI Responses'],
    [{ provider: 'openai', baseUrl: 'http://127.0.0.1:9/v1/responses' }, 'OpenAI Responses', 'OpenAI Chat Completions'],
    [{ provider: 'anthropic', baseUrl: 'http://127.0.0.1:9/v1/chat/completions' }, 'OpenAI Chat Completions', 'Anthropic Messages'],
  ]) {
    assert.throws(() => runtime.session('mock-model', { ...options, apiKey: 'test-key', workspace: workspace(t) }), (error) => {
      assert.equal(error.code, 'INVALID_ARGUMENT');
      assert.equal(error.message, `session.create failed: INVALID_ARGUMENT: base_url ends in the ${endpoint} endpoint path, but provider_kind_code and protocol_kind_code select ${selected}`);
      return true;
    });
  }
  assert.equal(runtime.sessions.size, 0);
  const session = runtime.session('mock-model', {
    provider: 'openai', openaiProtocol: 'responses', baseUrl: 'http://127.0.0.1:9/v1', apiKey: 'test-key', workspace: workspace(t),
  });
  session.close();
});

test('webSearch offers WebSearch on OpenAI Chat and Responses routes, which leave it out without one', { skip, timeout: TIMEOUT }, async (t) => {
  const backend = await withProvider(t, []);
  const routes = [
    { name: 'anthropic', options: {}, url: (provider) => provider.baseUrl, without: true },
    { name: 'chat', options: { provider: 'openai' }, url: (provider) => provider.openaiUrl, without: false },
    { name: 'responses', options: { provider: 'openai', openaiProtocol: 'responses' }, url: (provider) => provider.responsesUrl, without: false },
  ];
  for (const route of routes) {
    for (const configured of [false, true]) {
      const provider = await withProvider(t, [['text', 'done']]);
      const runtime = new metacodes.Runtime({ tools: ['Read', 'WebSearch', 'WebFetch'] });
      t.after(() => runtime.close());
      const webSearch = configured ? { baseUrl: backend.baseUrl, model: 'search-model', apiKey: 'search-key' } : undefined;
      const session = runtime.session('mock-model', {
        ...route.options, baseUrl: route.url(provider), apiKey: 'test-key', workspace: workspace(t), webSearch,
      });
      const result = await session.run('hello', { maxTurns: 1 });
      assert.equal(result.stopReason, 'end_turn', route.name);
      const tools = (provider.requests[0].tools || []).map((entry) => entry.name || (entry.function && entry.function.name));
      assert.equal(tools.includes('WebSearch'), configured || route.without, `${route.name} configured=${configured}`);
      assert.ok(tools.includes('WebFetch') && tools.includes('Read'), route.name);
      const search = session.describe().web_search;
      if (configured) assert.deepEqual(search, { base_url: backend.baseUrl, model: 'search-model', auth_scheme: null, credential: 'own' });
      else assert.equal(search, null);
    }
  }
  assert.equal(backend.requests.length, 0);
});

test('a webSearch backend answers WebSearch with its own model and key', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['tool', 'WebSearch', { query: 'zig language' }], ['text', 'done']]);
  const backend = await withProvider(t, [['text', 'Zig is a systems language.']]);
  const runtime = new metacodes.Runtime({ tools: ['WebSearch'] });
  t.after(() => runtime.close());
  const session = runtime.session('route-model', {
    provider: 'openai', baseUrl: provider.openaiUrl, apiKey: 'route-key', workspace: workspace(t), permissionMode: 'full_access',
    webSearch: { baseUrl: backend.baseUrl, model: 'search-model', apiKey: 'search-key' },
  });
  const result = await session.run('search the web for zig', { maxTurns: 4 });
  assert.equal(result.stopReason, 'end_turn');
  assert.equal(provider.requests.length, 2);
  assert.equal(backend.requests.length, 1);
  assert.equal(backend.requests[0].model, 'search-model');
  assert.equal(backend.authorizations[0], 'Bearer search-key');
  assert.ok(backend.requests[0].tools.some((entry) => entry.type === 'web_search_20250305'));
  assert.ok(provider.authorizations.every((value) => value === 'Bearer route-key'));
  assert.match(JSON.stringify(provider.requests[1].messages), /Zig is a systems language/);
});

test('webSearch keeps the Metask dialect and catalog of a route with a kept Metask listing', { skip, timeout: TIMEOUT }, (t) => {
  const root = workspace(t);
  const childScript = [
    "const assert = require('node:assert/strict');",
    "const crypto = require('node:crypto');",
    "const fs = require('node:fs');",
    "const path = require('node:path');",
    `const metacodes = require(${JSON.stringify(path.resolve(__dirname, '..'))});`,
    `const { startMockProvider } = require(${JSON.stringify(path.resolve(__dirname, 'mock_provider.js'))});`,
    '(async () => {',
    "  const provider = await startMockProvider([['text', 'one'], ['text', 'two']]);",
    '  try {',
    "    const digest = crypto.createHash('sha256').update(`${provider.baseUrl}\\0authorization\\0Bearer test-key`).digest('hex').slice(0, 32);",
    "    const kept = path.join(process.env.METACODES_HOME, 'cache', 'models', `${digest}.json`);",
    '    fs.mkdirSync(path.dirname(kept), { recursive: true });',
    "    const body = JSON.stringify({ data: [{ id: 'mock-model', max_tokens: 1234, max_input_tokens: 50000 }] });",
    '    fs.writeFileSync(kept, JSON.stringify({ schema_version: 1, fetched_at: Math.floor(Date.now() / 1000), base_url: provider.baseUrl, body }));',
    "    const runtime = new metacodes.Runtime({ tools: ['WebSearch'] });",
    '    try {',
    '      for (const webSearch of [undefined, { baseUrl: provider.baseUrl }]) {',
    "        const session = runtime.session('mock-model', { baseUrl: provider.baseUrl, apiKey: 'test-key', workspace: process.env.TEST_WORKSPACE, webSearch });",
    '        assert.equal(session.describe().max_tokens, 1234, `webSearch=${JSON.stringify(webSearch)}`);',
    "        await session.run('hello', { maxTurns: 1 });",
    '        assert.equal(provider.requests[provider.requests.length - 1].max_tokens, 1234, `webSearch=${JSON.stringify(webSearch)}`);',
    '        session.close();',
    '      }',
    '    } finally {',
    '      runtime.close();',
    '    }',
    '  } finally {',
    '    await provider.close();',
    '  }',
    '})().catch((err) => { console.error(err); process.exit(1); });',
  ].join('\n');
  const res = spawnSync(process.execPath, ['-e', childScript], {
    env: { ...process.env, METACODES_HOME: path.join(root, 'state'), TEST_WORKSPACE: root },
    encoding: 'utf8',
    timeout: TIMEOUT,
  });
  assert.equal(res.status, 0, `stdout:\n${res.stdout}\nstderr:\n${res.stderr}`);
});

test('webSearch options are checked before the Session is created and the library refuses a backend that needs a key', { skip }, (t) => {
  const runtime = new metacodes.Runtime({ tools: ['WebSearch'] });
  t.after(() => runtime.close());
  const base = { provider: 'openai', baseUrl: 'http://127.0.0.1:9/v1/chat/completions', apiKey: 'test-key', workspace: workspace(t) };
  for (const webSearch of ['http://127.0.0.1:9/v1/messages', [], { baseUrl: '' }, { baseUrl: 'http://127.0.0.1:9/v1/messages', protocol: 'responses' }, { baseUrl: 'http://127.0.0.1:9/v1/messages', model: 7 }, { baseUrl: 'http://127.0.0.1:9/v1/messages', apiKey: '' }]) {
    assert.throws(() => runtime.session('mock-model', { ...base, webSearch }), TypeError);
  }
  assert.throws(() => runtime.session('mock-model', { ...base, webSearch: { baseUrl: 'http://127.0.0.1:10/v1/messages', model: 'search-model' } }), /web_search_credential_required/);
  assert.throws(() => runtime.session('mock-model', { ...base, apiKey: '', webSearch: { baseUrl: 'http://127.0.0.1:9/v1/messages' } }), /apiKey/);
  assert.equal(runtime.sessions.size, 0);
  const session = runtime.session('mock-model', { ...base, webSearch: { baseUrl: 'http://127.0.0.1:9/v1/messages' } });
  assert.deepEqual(session.describe().web_search, { base_url: 'http://127.0.0.1:9/v1/messages', model: null, auth_scheme: null, credential: 'route' });
});

test('run constraints gate rejects before network and restores defaults', { skip }, async (t) => {
  const provider = await withProvider(t, [['text', 'allowed']]);
  const { session } = open(t, { tools: [] }, provider, workspace(t));
  const bounds = [];
  const denied = await session.run('budget', { requestGate: (bound) => { bounds.push(bound); return false; } });
  assert.equal(denied.stopReason, 'budget');
  assert.equal(provider.requests.length, 0);
  assert.equal(bounds[0].runId, 1n);
  assert.ok(bounds[0].maxInputTokens > 0n);
  assert.ok(bounds[0].maxOutputTokens > 0n);
  assert.equal((await session.run('ordinary', { constraints: {} })).text, 'allowed');
  assert.equal(provider.requests.length, 1);
});

test('run constraints gate asks before every WebSearch attempt and a refusal is a tool error', { skip, timeout: TIMEOUT }, async (t) => {
  const isSearch = (body) => (body.tools || []).some((entry) => entry.type === 'web_search_20250305');
  const search = ['tool', 'WebSearch', { query: 'fixture' }];
  const busy = ['status', 503, {}, { type: 'error', error: { type: 'api_error', message: 'busy' } }];
  const cases = [
    { answers: [true, false, true], script: [search, ['echo']], asked: 3, requests: 2, searches: 0, refused: true },
    { answers: [true, true, false, true], script: [search, busy, ['echo']], asked: 4, requests: 3, searches: 1, refused: true },
    { answers: [true, true, true], script: [search, ['text', 'search answer'], ['echo']], asked: 3, requests: 3, searches: 1, refused: false },
  ];
  for (const expected of cases) {
    const provider = await withProvider(t, expected.script);
    const { session } = open(t, { tools: ['WebSearch'] }, provider, workspace(t), { permissionMode: 'full_access' });
    const bounds = [];
    const result = await session.run('search', {
      maxTurns: 4,
      requestGate: (bound) => { bounds.push(bound); return expected.answers[bounds.length - 1] === true; },
    });
    assert.equal(result.stopReason, 'end_turn');
    assert.equal(bounds.length, expected.asked);
    assert.equal(provider.requests.length, expected.requests);
    assert.equal(provider.requests.filter(isSearch).length, expected.searches);
    assert.equal(/request gate refused/.test(result.text), expected.refused);
    if (expected.searches > 0) {
      const sent = provider.requests.find(isSearch);
      assert.equal(bounds[1].maxOutputTokens, BigInt(sent.max_tokens));
    }
  }
});

test('run constraints callback failure poisons the Session', { skip }, async (t) => {
  const provider = await withProvider(t, []);
  const { session } = open(t, { tools: [] }, provider, workspace(t));
  await assert.rejects(session.run('invalid callback', { requestGate: () => null }), TypeError);
  assert.equal(provider.requests.length, 0);
  await assert.rejects(session.run('poisoned'), /poison/);
});

test('run constraints background callbacks drain through asynchronous lifecycle', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['tool', 'Task', { description: 'leased', prompt: 'child', run_in_background: true }]]);
  const { session } = open(t, { tools: ['Task'] }, provider, workspace(t), { permissionMode: 'full_access' });
  let calls = 0;
  let childAsked;
  const asked = new Promise((resolve) => { childAsked = resolve; });
  await session.run('delegate', {
    maxTurns: 1,
    requestGate: (bound) => { assert.equal(bound.runId, 1n); if (++calls === 2) childAsked(); return calls === 1; },
  });
  await asked;
  await session.stopBackgroundWorkAsync();
  assert.ok(calls >= 2);
  assert.equal(provider.requests.length, 1);
  const closing = session.closeAsync();
  assert.throws(() => session.describe(), /lifecycle/);
  await closing;
});

test('sessionsDir option overrides METACODES_SESSIONS_DIR and persists transcripts under sessionsDir', { skip, timeout: TIMEOUT }, (t) => {
  assert.throws(() => new metacodes.Runtime({ sessionsDir: 123 }), TypeError);

  const root = workspace(t);
  const stateDir = path.join(root, 'state');
  const envSessions = path.join(root, 'env-sessions');
  const explicitSessions = path.join(root, 'explicit-sessions');
  const otherSessions = path.join(root, 'other-sessions');
  const workDir = path.join(root, 'work');
  fs.mkdirSync(workDir, { recursive: true });

  const childScript = [
    "const assert = require('node:assert/strict');",
    `const metacodes = require(${JSON.stringify(path.resolve(__dirname, '..'))});`,
    `const { startMockProvider } = require(${JSON.stringify(path.resolve(__dirname, 'mock_provider.js'))});`,
    '(async () => {',
    "  const provider = await startMockProvider([['text', 'persisted under explicit sessionsDir']]);",
    '  try {',
    '    const runtime = new metacodes.Runtime({ tools: [], sessionsDir: process.env.TEST_EXPLICIT_SESSIONS });',
    '    try {',
    "      const session = runtime.session('mock-model', {",
    "        baseUrl: provider.baseUrl, apiKey: 'test-key', workspace: process.env.TEST_WORKSPACE, persistTranscript: true,",
    '      });',
    "      const result = await session.run('hello explicit sessions');",
    "      assert.equal(result.text, 'persisted under explicit sessionsDir');",
    "      assert.equal(result.transcriptOutcome, 'written');",
    '      assert.throws(() => new metacodes.Runtime({ tools: [], sessionsDir: process.env.TEST_OTHER_SESSIONS }), /INVALID_ARGUMENT/);',
    '    } finally {',
    '      runtime.close();',
    '    }',
    '  } finally {',
    '    await provider.close();',
    '  }',
    '})().catch((err) => { console.error(err); process.exit(1); });',
  ].join('\n');

  const res = spawnSync(process.execPath, ['-e', childScript], {
    env: {
      ...process.env,
      METACODES_HOME: stateDir,
      METACODES_SESSIONS_DIR: envSessions,
      TEST_EXPLICIT_SESSIONS: explicitSessions,
      TEST_OTHER_SESSIONS: otherSessions,
      TEST_WORKSPACE: workDir,
    },
    encoding: 'utf8',
    timeout: TIMEOUT,
  });
  assert.equal(res.status, 0, `stdout:\n${res.stdout}\nstderr:\n${res.stderr}`);

  const findTranscripts = (dir) => {
    if (!fs.existsSync(dir)) return [];
    const found = [];
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) found.push(...findTranscripts(full));
      else if (entry.name === 'transcript.jsonl') found.push(full);
    }
    return found;
  };
  assert.equal(findTranscripts(path.join(explicitSessions, 'projects')).length, 1);
  assert.equal(fs.existsSync(path.join(envSessions, 'projects')), false);
  assert.equal(fs.existsSync(path.join(stateDir, 'projects')), false);
});

function runtimeChild(t, script, flags = []) {
  const home = workspace(t);
  const inherited = Object.fromEntries(Object.entries(process.env)
    .filter(([name]) => !/^(METACODES_(HOME|SESSIONS_DIR|LOG|LOG_FILE)|METASK_HOME|HOMEDRIVE|HOMEPATH)$/i.test(name)));
  const result = spawnSync(process.execPath, [...flags, '-e', `const assert = require('node:assert/strict');
const { Runtime } = require(process.env.TEST_SDK);
${script}`], {
    env: {
      ...inherited, HOME: home, USERPROFILE: home, TEST_SDK: path.resolve(__dirname, '..'),
      METACODES_AGENTCORE_LIB: path.resolve(metacodes.candidateLibraryPaths().find((candidate) => fs.existsSync(candidate))),
    },
    cwd: home, encoding: 'utf8', timeout: TIMEOUT,
  });
  assert.equal(result.status, 0, `stdout:\n${result.stdout}\nstderr:\n${result.stderr}`);
  return { home, stderr: result.stderr };
}

test('Skill overrides report the settings written in the workspace and preserve JSON refusals', { skip }, (t) => {
  runtimeChild(t, `
    const fs = require('node:fs');
    const path = require('node:path');
    const runtime = new Runtime({ tools: [] });
    const workspace_root = path.join(process.cwd(), 'project');
    fs.mkdirSync(workspace_root);
    const change = (state) => runtime.setSkillOverrides({ workspace_root, changes: [{ name: 'deploy', state }], names: ['notes'] });
    const result = change('user-invocable-only');
    assert.deepEqual(result.states, [
      { name: 'deploy', state: 'user-invocable-only', model_invocable: false, user_invocable: true },
      { name: 'notes', state: 'on', model_invocable: true, user_invocable: true },
    ]);
    const file = path.join(workspace_root, '.claude', 'settings.local.json');
    assert.equal(path.resolve(result.settings_path), file);
    const settings = () => JSON.parse(fs.readFileSync(file, 'utf8')).skillOverrides;
    assert.equal(settings().deploy, 'user-invocable-only');
    assert.throws(() => change('loud'), { name: 'AgentCoreError', code: 'INVALID_ARGUMENT',
      refusal: { error: 'invalid_state', name: 'deploy', state: 'loud' } });
    assert.equal(settings().deploy, 'user-invocable-only');
    assert.equal(change('off').states[0].state, 'off');
    assert.equal(settings().deploy, 'off');
    assert.throws(() => runtime.setSkillOverrides([]), TypeError);
    runtime.close();
  `);
});

test('Skill catalog handles can be collected before or after Runtime close', { skip }, (t) => {
  runtimeChild(t, `
    (async () => {
      const runtime = new Runtime({ tools: [] });
      const query = { workspaceRoot: process.cwd(), workspaceHome: process.cwd() };
      const collect = async () => {
        await new Promise(setImmediate);
        global.gc();
        await new Promise(setImmediate);
      };
      async function resolve() {
        const { catalog } = await runtime.resolveWorkspaceSkillCatalog(query);
        return new WeakRef(catalog);
      }
      const before = await resolve();
      await collect();
      assert.equal(before.deref(), undefined);
      const after = await resolve();
      runtime.close();
      await collect();
      assert.equal(after.deref(), undefined);
    })().catch((error) => { console.error(error); process.exitCode = 1; });
  `, ['--expose-gc']);
});

test('transcript transfers and progress pass through unknown JSON fields and numbers', { skip }, async (t) => {
  const runtime = new metacodes.Runtime({ tools: [] });
  t.after(() => runtime.close());
  const request = { copy_id: 'copy', extra_option: { nested_value: 3.5 } };
  const response = '{"state":"running","bytes_done":7,"extra_field":[{"value_ns":1000000000000000001,"ratio":0.5}]}';
  function reply(handle, json) {
    assert.equal(handle, runtime._handle);
    assert.deepEqual(JSON.parse(json), request);
    return response;
  }
  runtime._native = Object.create(runtime._native, {
    runtimeTranscriptExportSession: { value: async (...args) => reply(...args) },
    runtimeTranscriptImportSession: { value: async (...args) => reply(...args) },
    runtimeTranscriptImportProgress: { value: reply },
  });
  const expected = JSON.parse(response);
  assert.deepEqual(runtime.importProgress(request), expected);
  assert.deepEqual(await runtime.exportSession(request), expected);
  assert.deepEqual(await runtime.importSession(request), expected);
});

test('a masked export imports into another state directory, reports progress and reopens with history', { skip, timeout: TIMEOUT }, (t) => {
  const cwd = workspace(t);
  const destDir = workspace(t);
  const shared = `
    const { startMockProvider } = require(process.env.TEST_SDK + '/test/mock_provider.js');
    const { AgentCoreError } = require(process.env.TEST_SDK);
    const cwd = ${JSON.stringify(cwd)};
    const destDir = ${JSON.stringify(destDir)};
    const modelCapabilities = [{ model: 'mock-model', maxInputTokens: 4000000, maxTokens: 1000 }];
    const runtime = new Runtime({ tools: [], settings: { stateDir: 'state', sessionsDir: 'sessions' } });
    const invalid = (kind) => (error) => error instanceof AgentCoreError && error.status === 1 && error.refusal.error === kind;
  `;
  runtimeChild(t, shared + `
    (async () => {
      const provider = await startMockProvider([['text', 'remember this answer']]);
      const session = runtime.session('mock-model', {
        apiKey: 'test-key', baseUrl: provider.baseUrl, workspace: cwd, persistTranscript: true, autoTitle: false, modelCapabilities,
      });
      const sessionId = session.describe().session_id;
      const result = await session.run('original question ' + 'word '.repeat(400000));
      assert.equal(result.transcriptOutcome, 'written');
      session.close();
      const request = { cwd, session_id: sessionId, dest_dir: destDir };
      const writing = runtime.exportSession(request);
      assert.throws(() => runtime.close(), { code: 'BUSY' });
      const exported = await writing;
      assert.equal(exported.session_id, sessionId);
      assert.equal(exported.dest_dir, destDir);
      assert.ok(exported.files.some((file) => file.name === 'transcript.jsonl'));
      for (const file of exported.files) {
        assert.equal(file.masked_lines, 0);
        assert.equal(file.bytes, require('node:fs').statSync(require('node:path').join(destDir, file.name)).size);
      }
      assert.equal(exported.total_bytes, exported.files.reduce((sum, file) => sum + file.bytes, 0));
      await assert.rejects(runtime.exportSession(request), invalid('dest_dir_occupied'));
      runtime.close();
      await provider.close();
    })();`);
  runtimeChild(t, shared + `
    (async () => {
      assert.deepEqual(runtime.listSessions({ cwd }).sessions, []);
      assert.throws(() => runtime.importProgress({ copy_id: 'two words' }), invalid('invalid_copy_id'));
      const path = require('node:path').join(destDir, 'transcript.jsonl');
      const copy_id = 'copy-1';
      const request = { cwd, source: 'metacodes', path, copy_id, report_id: 'report-123' };
      await assert.rejects(runtime.importSession({ ...request, path: 'relative' }), invalid('invalid_path'));
      let finished = false;
      const loading = runtime.importSession(request).finally(() => { finished = true; });
      assert.throws(() => runtime.close(), { code: 'BUSY' });
      let progress;
      do {
        progress = runtime.importProgress({ copy_id });
        if (progress.state === 'running') break;
        await new Promise((resolve) => setImmediate(resolve));
      } while (!finished);
      const imported = await loading;
      assert.equal(progress.state, 'running');
      assert.equal(typeof progress.files_done, 'number');
      assert.equal(typeof progress.bytes_done, 'number');
      assert.ok(progress.files_total === null || typeof progress.files_total === 'number');
      assert.ok(progress.bytes_total === null || typeof progress.bytes_total === 'number');
      assert.equal(runtime.importProgress({ copy_id: 'other' }).state, 'none');
      assert.deepEqual(runtime.importProgress({ copy_id }), { state: 'none' });
      assert.equal(imported.message_count, 2);
      assert.equal(imported.format_version, 1);
      assert.equal(typeof imported.created_at_ms, 'number');
      assert.equal(typeof imported.last_modified_ns, 'number');
      assert.ok(imported.last_modified_ns > Number.MAX_SAFE_INTEGER);
      assert.equal(imported.tool_results.bytes, 0);
      assert.ok(imported.title.startsWith('[report-123]'));
      const provider = await startMockProvider([['text', 'continued']]);
      const reopened = runtime.session('mock-model', {
        apiKey: 'test-key', baseUrl: provider.baseUrl, workspace: cwd, savedSessionId: imported.session_id, autoTitle: false, modelCapabilities,
      });
      const saved = runtime.readMessages({ cwd, session_id: imported.session_id });
      assert.match(JSON.stringify(saved.messages), /remember this answer/);
      assert.equal((await reopened.run('continue')).text, 'continued');
      const history = JSON.stringify(provider.requests[0].messages);
      assert.match(history, /original question/);
      assert.match(history, /remember this answer/);
      runtime.close();
      await provider.close();
    })();`);
});

test('the durable budget bounds input and durable_workspace writes the Run journal', { skip, timeout: TIMEOUT }, (t) => {
  runtimeChild(t, `
    const { startMockProvider } = require(process.env.TEST_SDK + '/test/mock_provider.js');
    const fs = require('node:fs');
    const path = require('node:path');
    (async () => {
      const provider = await startMockProvider([['text', 'first'], ['text', 'second']]);
      const runtime = new Runtime({ tools: [], settings: { stateDir: 'state' } });
      const durableBudget = {
        hardBytes: 80n << 20n, softBytes: 60n << 20n, inputCapBytes: 1024n,
        providerRequestCapBytes: 16n << 20n, providerResultCapBytes: 4n << 20n,
        toolResultCapBytes: 2n << 20n, mcpResultCapBytes: 2n << 20n,
        auditReserveBytes: 4096n, terminalReserveBytes: 1024n,
      };
      const host = { baseUrl: provider.baseUrl, apiKey: 'test-key', durableBudget, runJournalMode: 'durable_workspace' };
      const invalid = { name: 'AgentCoreError', code: 'INVALID_ARGUMENT' };
      assert.throws(() => runtime.session('mock-model', { ...host, runJournalMode: 5 }), TypeError);
      assert.throws(() => runtime.session('mock-model', { ...host, runJournalMode: 'unknown' }),
        { name: 'Error', message: /runJournalMode must be one of/ });
      for (const value of [null, [], 5]) {
        assert.throws(() => runtime.session('mock-model', { ...host, durableBudget: value }), TypeError);
      }
      for (const field of Object.keys(durableBudget)) {
        const create = (value) => runtime.session('mock-model', { ...host, durableBudget: { ...durableBudget, [field]: value } });
        assert.throws(() => create(1), TypeError, field);
        assert.throws(() => create(-1n), RangeError, field);
        assert.throws(() => create(2n ** 64n), RangeError, field);
      }
      assert.throws(() => runtime.session('mock-model', { ...host, durableBudget: { ...durableBudget, softBytes: 0n } }), invalid);
      const session = runtime.session('mock-model', host);
      const journal = path.join('state', 'agentcore', 'sessions', session.describe().session_id, 'tool-observations.jsonl');
      assert.equal(session.describe().budget.soft_bytes, Number(durableBudget.softBytes));
      await assert.rejects(session.run('x'.repeat(2048)), { code: 'CHECKPOINT_BUDGET_REQUIRED' });
      assert.equal((await session.run('short')).text, 'first');
      const size = fs.statSync(journal).size;
      assert.ok(size > 0);
      const { data } = session.exportState();
      session.close();
      const restored = runtime.restoreSession({ ...host, checkpoint: data });
      assert.equal(restored.describe().budget.hard_bytes, Number(durableBudget.hardBytes));
      assert.equal((await restored.run('second')).text, 'second');
      assert.ok(fs.statSync(journal).size > size);
      runtime.close();
      await provider.close();
    })();`);
});

test('checkpoint limits apply to both exports and restore without truncating integers', { skip }, async (t) => {
  const provider = await withProvider(t, [['text', 'reply']]);
  const root = workspace(t);
  const { runtime, session } = open(t, { tools: [] }, provider, root);
  await session.run('one');
  const limits = { maxMessages: 1n };
  const refused = { name: 'AgentCoreError', code: 'RESOURCE_LIMIT' };
  for (const name of ['exportState', 'exportCheckpoint']) {
    assert.throws(() => session[name]({ limits }), refused);
    assert.throws(() => session[name]({ limits: { chunkBytes: 0 } }), { name: 'AgentCoreError', code: 'INVALID_ARGUMENT' });
    assert.throws(() => session[name]({ limits: { hardBytes: 2n ** 64n + 4096n } }), RangeError);
    assert.throws(() => session[name]({ limits: { hardBytes: 2n ** 32n + 4096n } }), refused);
  }
  const { data } = session.exportCheckpoint({ limits: { chunkBytes: 64, maxMessages: 2n } });
  session.close();
  const host = { apiKey: 'test-key', baseUrl: provider.baseUrl, workspace: root, checkpoint: data };
  assert.throws(() => runtime.restoreSession({ ...host, limits }), refused);
  const restored = runtime.restoreSession({ ...host, limits: { maxMessages: 2n, chunkBytes: 32 } });
  assert.equal(restored.describe().conversation.message_count, 2);
});

test('checkpoint limits distinguish type and range errors on export and restore', { skip }, async (t) => {
  const { runtime, session } = open(t, { tools: [] }, await withProvider(t, []), workspace(t));
  const { data } = session.exportState();
  for (const apply of [
    (limits) => session.exportState({ limits }),
    (limits) => session.exportCheckpoint({ limits }),
    (limits) => runtime.restoreSession({ checkpoint: data, limits, apiKey: 'test-key' }),
  ]) {
    for (const value of [null, [], 5]) assert.throws(() => apply(value), TypeError);
    for (const field of ['hardBytes', 'maxSectionBytes', 'maxStringBytes', 'maxMessages', 'maxBlocksPerMessage']) {
      assert.throws(() => apply({ [field]: 1 }), TypeError, field);
      assert.throws(() => apply({ [field]: -1n }), RangeError, field);
      assert.throws(() => apply({ [field]: 2n ** 64n }), RangeError, field);
    }
    assert.throws(() => apply({ chunkBytes: 1n }), TypeError);
    for (const chunkBytes of [-1, 1.5, NaN, Infinity, 2 ** 32]) {
      assert.throws(() => apply({ chunkBytes }), RangeError);
    }
  }
});

test('Runtime prices, layout, signal policy, telemetry and product settings hold for the process', { skip, timeout: TIMEOUT }, (t) => {
  runtimeChild(t, `
    const fs = require('node:fs');
    const path = require('node:path');
    const { startMockProvider } = require(path.join(process.env.TEST_SDK, 'test', 'mock_provider'));
    for (const key of Object.keys(process.env)) if (/^OTEL_/i.test(key)) delete process.env[key];
    process.env.METACODES_SPANS = 'on';
    const price = {
      model: 'mock-model', inputPerMtok: 1000000.25, outputPerMtok: 1.125, cacheReadPerMtok: 0.25, cacheWritePerMtok: 0.75,
    };
    const settings = {
      stateDir: 'state', sessionsDir: 'saved', modelPrices: [price], installLayout: 'release', signalPolicy: 'sigpipe_ignored',
      telemetry: 'on', kgServiceExecutable: process.execPath, writerProduct: 'node-test',
    };
    const create = (change) => new Runtime({ settings: { ...settings, ...change } });
    for (const invalid of [
      { modelPrices: {} }, { modelPrices: [null] }, { modelPrices: [{ ...price, inputPerMtok: 2n }] },
      { writerProduct: 42 }, { kgServiceExecutable: false }, { signalPolicy: 1 }, { installLayout: [] }, { telemetry: true },
    ]) assert.throws(() => create(invalid), TypeError);
    for (const invalid of [
      { modelPrices: [{ ...price, cacheWritePerMtok: -1 }] }, { modelPrices: [{ ...price, outputPerMtok: NaN }] },
      { writerProduct: 'a'.repeat(129) }, { kgServiceExecutable: 'relative' },
    ]) assert.throws(() => create(invalid), { name: 'AgentCoreError', code: 'INVALID_ARGUMENT' });
    create().close();
    const changes = [
      { installLayout: 'development' }, { signalPolicy: 'default' }, { telemetry: 'off' },
      { kgServiceExecutable: '' }, { writerProduct: 'changed' }, { modelPrices: [] },
    ];
    for (const field of ['inputPerMtok', 'outputPerMtok', 'cacheReadPerMtok', 'cacheWritePerMtok']) {
      changes.push({ modelPrices: [{ ...price, [field]: price[field] + 0.125 }] });
    }
    for (const change of changes) assert.throws(() => create(change), { name: 'AgentCoreError', code: 'INVALID_ARGUMENT' });
    const runtime = create();
    (async () => {
      const provider = await startMockProvider([['tool', 'Read', { file_path: 'missing' }], ['text', 'done']]);
      try {
        const session = runtime.session('mock-model', {
          apiKey: 'test-key', baseUrl: provider.baseUrl, persistTranscript: true, autoTitle: false, permissionMode: 'full_access',
        });
        session.setRunPolicy({ cost_budget_usd: 1 });
        assert.equal((await session.run('read')).stopReason, 'budget');
        const id = session.describe().session_id;
        session.close();
        const projects = path.resolve('saved', 'projects');
        const directory = path.join(projects, fs.readdirSync(projects)[0], id);
        assert.equal(JSON.parse(fs.readFileSync(path.join(directory, 'meta.json'))).writer_product, 'node-test');
        assert.ok(fs.statSync(path.join(directory, 'spans.jsonl')).size > 0);
      } finally {
        runtime.close();
        await provider.close();
      }
    })();`);
});

test('stateDir and the log settings of the first Runtime hold for the process', { skip, timeout: TIMEOUT }, (t) => {
  const { home, stderr } = runtimeChild(t, `
    const settings = { stateDir: 'state', logLevel: 'info', logFile: 'agent.log', logStderr: 'suppressed' };
    new Runtime({ tools: [], settings }).close();
    new Runtime({ tools: [], settings }).close();
    new Runtime({ tools: [] }).close();
    new Runtime({ tools: [], settings: {} }).close();
    for (const change of [{ stateDir: 'other' }, { logLevel: 'debug' }, { logFile: 'other.log' }, { logStderr: 'allowed' }]) {
      assert.throws(() => new Runtime({ tools: [], settings: { ...settings, ...change } }), (error) => error.code === 'INVALID_ARGUMENT');
    }
    assert.throws(() => new Runtime({ tools: [], settings: { logStderr: 'allowed' } }), (error) => error.code === 'INVALID_ARGUMENT');`);
  assert.equal(stderr, '');
  assert.match(fs.readFileSync(path.join(home, 'agent.log'), 'utf8'), /runtime settings applied/);
  assert.ok(!fs.existsSync(path.join(home, 'state', 'models.toml')));
  assert.deepEqual(fs.readdirSync(home).filter((name) => /other|metacodes|metask/.test(name)), []);
});

test('logModules overrides logLevel for one module and stderr stays the default', { skip, timeout: TIMEOUT }, (t) => {
  const quiet = runtimeChild(t, "new Runtime({ tools: [], settings: { stateDir: 'state', logLevel: 'error' } }).close();");
  assert.doesNotMatch(quiet.stderr, /runtime settings applied/);
  const loud = runtimeChild(t, "new Runtime({ tools: [], settings: { stateDir: 'state', logLevel: 'error', logModules: 'agentcore:info' } }).close();");
  assert.match(loud.stderr, /runtime settings applied/);
});

test('settings.sessionsDir and sessionsDir name the same setting', { skip, timeout: TIMEOUT }, (t) => {
  runtimeChild(t, `
    new Runtime({ tools: [], settings: { sessionsDir: 'sessions' } }).close();
    new Runtime({ tools: [], sessionsDir: 'sessions' }).close();
    new Runtime({ tools: [], sessionsDir: 'sessions', settings: { sessionsDir: 'sessions' } }).close();
    for (const other of [{ sessionsDir: 'other' }, { settings: { sessionsDir: 'other' } }]) {
      assert.throws(() => new Runtime({ tools: [], ...other }), (error) => error.code === 'INVALID_ARGUMENT');
    }`);
});

test('a session restored from a checkpoint goes on with its history, id and Run numbers', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [
    ['text', 'first answer'], ['tool', 'where', {}], ['text', 'second answer'], ['text', 'third answer'],
  ]);
  const root = workspace(t);
  const calls = [];
  const where = metacodes.tool({ name: 'where', handler: (_, { sessionId, runId }) => { calls.push({ sessionId, runId }); return 'here'; } });
  const options = { permissionMode: 'bypassPermissions' };
  const { runtime, session } = open(t, { tools: ['Read'], hostTools: [where] }, provider, root, options);
  assert.equal(session.restoreReport, null);
  await session.run('remember the number 4827');
  const id = session.describe().session_id;
  const checkpoint = session.exportCheckpoint();
  assert.ok(Buffer.isBuffer(checkpoint.data) && checkpoint.data.length > 0);
  assert.equal(checkpoint.checkpointGeneration, 1n);
  assert.match(checkpoint.digest, /^[0-9a-f]{64}$/);
  assert.equal(session.exportCheckpoint().checkpointGeneration, 2n);

  const restore = (extra = {}) => runtime.restoreSession({
    checkpoint: checkpoint.data, baseUrl: provider.baseUrl, apiKey: 'test-key', workspace: root, ...options, ...extra,
  });
  assert.throws(() => restore(), { code: 'LOGICAL_SESSION_CONFLICT' });
  session.close();
  assert.throws(() => session.exportCheckpoint());

  const restored = restore({ onEvent: () => {} });
  assert.equal(restored.model, 'mock-model');
  assert.equal(restored.describe().session_id, id);
  assert.equal(restored.describe().origin, 'restored');
  assert.equal(restored.restoreReport.health, 'complete');
  assert.equal(restored.restoreReport.session_id, id);
  const result = await restored.run('where are you?');
  assert.equal(result.text, 'second answer');
  assert.equal(result.runId, 2n);
  assert.deepEqual(calls, [{ sessionId: id, runId: 2n }]);
  const sent = provider.requests[1].messages;
  assert.match(JSON.stringify(sent[0]), /remember the number 4827/);
  assert.match(JSON.stringify(sent[1]), /first answer/);
  restored.close();

  const copy = restore({ checkpoint: new Uint8Array(checkpoint.data) });
  assert.equal((await copy.run('again')).text, 'third answer');
  assert.equal(provider.requests[3].messages.length, 3);
});

test('Run ids stay exact up to the largest uint64, also through a checkpoint', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['tool', 'where', {}], ['text', 'one'], ['tool', 'where', {}], ['text', 'two']]);
  const root = workspace(t);
  const seen = [];
  const where = metacodes.tool({ name: 'where', handler: (_, { runId }) => { seen.push(runId); return 'here'; } });
  const { runtime, session } = open(t, { tools: [], hostTools: [where] }, provider, root, { permissionMode: 'bypassPermissions' });
  const last = 2n ** 64n - 1n;
  const requestGate = ({ runId }) => { seen.push(runId); return true; };
  session._nextRunId = last - 1n;
  const first = await session.run('go', { requestGate });
  assert.deepEqual([first.text, first.runId, ...seen.splice(0)], ['one', ...Array(4).fill(last - 1n)]);
  const { data } = session.exportCheckpoint();
  session.close();

  const restored = runtime.restoreSession({
    checkpoint: data, baseUrl: provider.baseUrl, apiKey: 'test-key', workspace: root, permissionMode: 'bypassPermissions',
  });
  assert.equal(restored.abort(), 'TOO_LATE');
  const second = await restored.run('go on', { requestGate });
  assert.deepEqual([second.text, second.runId, ...seen.splice(0)], ['two', ...Array(4).fill(last)]);
  assert.equal(restored.abort(), 'TOO_LATE');
  await assert.rejects(restored.run('one too many'), /used its last Run id/);
  assert.equal(restored.abort(), 'TOO_LATE');
  assert.equal(provider.requests.length, 4);
});

test('Run ids, time context and offset reach the provider on normal and constrained Runs', { skip }, async (t) => {
  const provider = await withProvider(t, [['text', 'one'], ['text', 'two']]);
  const { session } = open(t, { tools: [] }, provider, workspace(t));
  const runId = 2n ** 60n + 7n;
  for (const options of [{ runId: 123 }, { timeContext: 5 }, { utcOffsetMinutes: 1n }]) {
    await assert.rejects(session.run('invalid', options), TypeError);
  }
  for (const options of [
    { runId: 2n ** 64n }, { runId: -1n }, { utcOffsetMinutes: 1.5 },
    { utcOffsetMinutes: -(2 ** 31) - 1 }, { utcOffsetMinutes: 2 ** 31 },
  ]) {
    await assert.rejects(session.run('invalid', options), RangeError);
  }
  await assert.rejects(session.run('invalid', { timeContext: 'unknown' }),
    { name: 'Error', message: /timeContext must be one of/ });
  for (const options of [
    { runId: 0n },
    { timeContext: 'utc_offset', utcOffsetMinutes: -841 }, { timeContext: 'off', utcOffsetMinutes: 15 },
    { timeContext: 'utc_offset', contextBlocks: [{ label: 'currentDate', text: 'today' }] },
  ]) await assert.rejects(session.run('invalid', options), { name: 'AgentCoreError', code: 'INVALID_ARGUMENT' });
  const first = await session.stream('hello', { runId, timeContext: 'off' }).result;
  assert.equal(first.runId, runId);
  assert.doesNotMatch(JSON.stringify(provider.requests[0].messages), /currentDate/);
  await assert.rejects(session.run('repeat', { runId }), { code: 'STALE_RUN' });
  const second = await session.run('go on', { timeContext: 'utc_offset', utcOffsetMinutes: -210, constraints: {} });
  assert.equal(second.runId, runId + 1n);
  assert.match(JSON.stringify(provider.requests[1].messages), /UTC-03:30/);
  assert.equal(provider.requests.length, 2);
});

async function compactFixture(t, summary) {
  const provider = await withProvider(t, [
    ...Array(5).fill(['text', 'reply']), ['text', 'full', 120000], summary, ['text', 'continued'],
  ]);
  const root = workspace(t);
  const { runtime, session } = open(t, { tools: [] }, provider, root);
  await session.run('old conversation ' + 'A'.repeat(8192));
  for (let i = 0; i < 5; i++) await session.run('recent context');
  return { runtime, session, root, provider };
}

test('compact ids distinguish type and range errors before reaching the library', { skip }, async (t) => {
  const { session } = open(t, { tools: [] }, await withProvider(t, []), workspace(t));
  await assert.rejects(session.compact(7), TypeError);
  assert.throws(() => session.abortCompact('a'), TypeError);
  for (const id of [-1n, 2n ** 64n]) {
    await assert.rejects(session.compact(id), RangeError);
    assert.throws(() => session.abortCompact(id), RangeError);
  }
  assert.equal((await session.compact()).outcome, 'no_change');
});

test('manual compact keeps a summary in the next request and resumes its id after restore', { skip, timeout: TIMEOUT }, async (t) => {
  const { runtime, session, root, provider } = await compactFixture(t, ['text', '<summary>kept the totals</summary>']);
  const id = 2n ** 60n + 1n;
  await assert.rejects(session.compact(0n), { name: 'AgentCoreError', code: 'INVALID_ARGUMENT' });
  const result = await session.compact(id);
  assert.equal(result.outcome, 'compacted');
  assert.ok(result.beforeContextTokens > result.afterContextTokens);
  assert.deepEqual([result.windowTokens, result.manualCompactThreshold], [200000n, 100000n]);
  assert.deepEqual([result.inputTokens, result.outputTokens, result.cacheReadInputTokens, result.cacheCreationInputTokens],
    [11n, 7n, 0n, 0n]);
  assert.deepEqual([result.transcriptOutcome, result.transcriptError, result.diagnostic], ['none', null, '']);
  await assert.rejects(session.compact(id), { code: 'STALE_COMPACT' });
  assert.throws(() => session.abortCompact(id), { code: 'TOO_LATE' });
  assert.equal((await session.run('what happened?')).text, 'continued');
  const history = JSON.stringify(provider.requests.at(-1).messages);
  assert.match(history, /kept the totals/);
  assert.doesNotMatch(history, /A{128}/);
  const { data } = session.exportState();
  session.close();
  const restored = runtime.restoreSession({ checkpoint: data, workspace: root, baseUrl: provider.baseUrl, apiKey: 'test-key' });
  const idle = await restored.compact();
  assert.equal(idle.outcome, 'no_change');
  assert.equal(idle.beforeContextTokens, idle.afterContextTokens);
  assert.equal(idle.inputTokens, 0n);
  assert.equal(provider.requests.length, 8);
});

for (const [timing, id, delayAdmission] of [
  ['immediately', undefined, false],
  ['after setImmediate', 7n, false],
  ['immediately', 27n, true],
  ['after setImmediate', undefined, true],
]) {
  const delay = delayAdmission ? ' before admission' : '';
  test(`abortCompact ${timing}${delay} preserves history and allows another Run`, { skip, timeout: TIMEOUT }, async (t) => {
    const { session, provider } = await compactFixture(t, ['text', '<summary>abridged</summary>']);
    const before = session.describe().conversation;
    if (delayAdmission) {
      const native = session._native;
      session._native = Object.create(native, {
        sessionCompact: { value: async (...args) => {
          for (let i = 0; i < 3; i++) await new Promise(setImmediate);
          return native.sessionCompact(...args);
        } },
      });
    }
    const pending = session.compact(id);
    if (timing === 'after setImmediate') await new Promise((resolve) => setImmediate(resolve));
    let abort;
    try {
      abort = session.abortCompact(id);
    } catch (error) {
      abort = error;
    }
    const { outcome, diagnostic } = await pending;
    assert.deepEqual({ abort, outcome, diagnostic }, { abort: undefined, outcome: 'aborted', diagnostic: '' });
    assert.deepEqual(session.describe().conversation, before);
    assert.throws(() => session.abortCompact(id), { name: 'AgentCoreError', code: 'TOO_LATE' });
    assert.equal((await session.run('continue')).stopReason, 'end_turn');
    assert.match(JSON.stringify(provider.requests.at(-1).messages), /A{128}/);
  });
}

test('a refused compact clears pending cancellation before the id is reused', { skip, timeout: TIMEOUT }, async (t) => {
  const { session } = await compactFixture(t, ['text', '<summary>abridged</summary>']);
  const native = session._native;
  let attempts = 0;
  session._native = Object.create(native, {
    sessionCompact: { value: async () => { throw new metacodes.AgentCoreError('session_control.compact', 3, 'BUSY'); } },
    sessionAbortCompact: { value: (...args) => {
      attempts++;
      return native.sessionAbortCompact(...args);
    } },
  });
  const refused = session.compact(7n);
  session.abortCompact();
  session.abortCompact(7n);
  await assert.rejects(refused, { code: 'BUSY' });
  assert.equal(attempts, 1);
  session._native = native;
  assert.equal((await session.compact(7n)).outcome, 'compacted');
});

test('abortCompact interrupts a pending summary while the JS thread can still serve requests', { skip, timeout: TIMEOUT }, async (t) => {
  let started;
  const waiting = new Promise((resolve) => { started = resolve; });
  const { session, provider } = await compactFixture(t, ['hold', started]);
  const before = session.describe().conversation;
  assert.throws(() => session.abortCompact(1n), { name: 'AgentCoreError', code: 'INVALID_ARGUMENT' });
  const pending = session.compact();
  await waiting;
  assert.throws(() => session.close(), { code: 'BUSY' });
  await assert.rejects(session.closeAsync(), { code: 'BUSY' });
  await assert.rejects(session.run('busy'), { code: 'BUSY' });
  await assert.rejects(session.compact(), { code: 'BUSY' });
  assert.throws(() => session.abortCompact(0n), { name: 'AgentCoreError', code: 'INVALID_ARGUMENT' });
  assert.throws(() => session.abortCompact(2n), { name: 'AgentCoreError', code: 'INVALID_ARGUMENT' });
  session.abortCompact();
  const result = await pending;
  assert.equal(result.outcome, 'aborted');
  assert.equal(result.diagnostic, '');
  assert.deepEqual(session.describe().conversation, before);
  assert.equal((await session.run('continue')).text, 'continued');
  assert.match(JSON.stringify(provider.requests.at(-1).messages), /A{128}/);
});

test('a failed summary resolves with the library diagnostic and preserves history', { skip, timeout: TIMEOUT }, async (t) => {
  const { session } = await compactFixture(t, ['status', 400, {}, { type: 'error', error: { type: 'invalid_request_error', message: 'no summary' } }]);
  const before = session.describe().conversation;
  const result = await session.compact();
  assert.equal(result.outcome, 'aborted');
  assert.match(result.diagnostic, /HTTP 400.*Conversation is unchanged/);
  assert.deepEqual(session.describe().conversation, before);
});

test('exportState keeps the messages a compaction folded, exportCheckpoint only their summary', { skip, timeout: TIMEOUT }, async (t) => {
  const tooLong = { type: 'error', error: { type: 'invalid_request_error', message: 'prompt is too long: 210000 tokens > 200000 maximum' } };
  const provider = await withProvider(t, [
    ...Array.from({ length: 10 }, (_, index) => ['text', `answer ${index}`]), ['status', 400, {}, tooLong],
    ['text', '<summary>numbers were named</summary>'], ['text', 'four'],
  ]);
  const root = workspace(t);
  const { runtime, session } = open(t, { tools: [] }, provider, root);
  for (let index = 0; index < 10; index++) await session.run(`question ${index} ${'word '.repeat(500)}`);
  assert.equal((await session.run('one more')).text, 'four');
  const compacted = session.describe().conversation;
  assert.ok(compacted.compact_boundary > 0);
  const projected = session.exportCheckpoint();
  const full = session.exportState();
  session.close();
  const history = ({ data }) => {
    const restored = runtime.restoreSession({ checkpoint: data, apiKey: 'test-key', baseUrl: provider.baseUrl, workspace: root });
    const { conversation } = restored.describe();
    restored.close();
    return conversation;
  };
  assert.deepEqual(history(full), compacted);
  const folded = history(projected);
  assert.equal(folded.compact_boundary, 0);
  assert.ok(folded.message_count < compacted.message_count);
  const holds = (text) => [full, projected].map(({ data }) => data.includes(text));
  assert.deepEqual(holds('question 0 '), [true, false]);
  assert.deepEqual(holds('question 9 '), [true, true]);
  assert.deepEqual(holds('numbers were named'), [true, true]);
});

test('a session restored from a saved one leaves the saved conversation as it is', { skip, timeout: TIMEOUT }, (t) => {
  runtimeChild(t, `
    const { startMockProvider } = require(process.env.TEST_SDK + '/test/mock_provider.js');
    (async () => {
      const provider = await startMockProvider([['text', 'one'], ['text', 'two']]);
      const runtime = new Runtime({ tools: [], sessionsDir: 'sessions' });
      const options = { baseUrl: provider.baseUrl, apiKey: 'test-key', workspace: '.' };
      const session = runtime.session('mock-model', { ...options, persistTranscript: true });
      await session.run('hello');
      const { data } = session.exportState();
      session.close();
      const listed = () => runtime.listSessions({ cwd: process.cwd() }).sessions;
      const before = listed();
      const restored = runtime.restoreSession({ ...options, checkpoint: data });
      const result = await restored.run('go on');
      assert.equal(result.text, 'two');
      assert.equal(result.transcriptOutcome, 'none');
      restored.close();
      assert.equal(before.length, 1);
      assert.deepEqual(listed(), before);
      runtime.close();
      await provider.close();
    })();`);
});

test('a restored session keeps its grants under the same permissions and reports the ones it lost', { skip, timeout: TIMEOUT }, async (t) => {
  const root = workspace(t);
  const note = path.join(root, 'note.txt');
  const write = (content) => ['tool', 'Write', { file_path: note, content }];
  const provider = await withProvider(t, [write('one'), ['text', 'ok'], ['tool', 'Read', { file_path: note }], write('two'), ['text', 'ok']]);
  let asked = 0;
  const host = { onUiRequest: (request) => { asked += 1; return request.allowSession(); } };
  const { runtime, session } = open(t, { tools: ['Read', 'Write'] }, provider, root, host);
  await session.run('write one');
  const { data } = session.exportCheckpoint();
  session.close();
  const restore = (extra) => runtime.restoreSession({
    checkpoint: data, baseUrl: provider.baseUrl, apiKey: 'test-key', workspace: root, ...host, ...extra,
  });
  const narrowed = restore({ permissionMode: 'dontAsk' });
  assert.equal(narrowed.restoreReport.health, 'degraded');
  assert.deepEqual(narrowed.restoreReport.issues.map((issue) => issue.canonical_name), ['Write']);
  narrowed.close();
  const same = restore();
  assert.equal(same.restoreReport.health, 'complete');
  await same.run('write two');
  assert.equal(fs.readFileSync(note, 'utf8'), 'two');
  assert.equal(asked, 1);
});

test('a checkpoint that cannot be exported or restored leaves no session', { skip, timeout: TIMEOUT }, async (t) => {
  const provider = await withProvider(t, [['tool', 'probe', {}], ['text', 'done']]);
  const root = workspace(t);
  const refused = [];
  const probe = metacodes.tool({
    name: 'probe',
    handler: () => {
      for (const name of ['exportCheckpoint', 'exportState']) {
        try { session[name](); } catch (error) { refused.push(error.code); }
      }
      return 'ok';
    },
  });
  const { runtime, session } = open(t, { tools: [], hostTools: [probe] }, provider, root, { permissionMode: 'bypassPermissions' });
  const run = session.run('call the probe');
  assert.throws(() => session.exportCheckpoint(), { code: 'BUSY' });
  assert.throws(() => session.exportState(), { code: 'BUSY' });
  await run;
  assert.deepEqual(refused, ['BUSY', 'BUSY']);
  const { data } = session.exportState();
  session.close();

  const host = { apiKey: 'test-key', baseUrl: provider.baseUrl, workspace: root };
  for (const checkpoint of [undefined, null, '', data.toString('base64'), new Uint8Array(0), data.buffer, new Uint16Array(8), [...data]]) {
    assert.throws(() => runtime.restoreSession({ ...host, checkpoint }), /non-empty Uint8Array/);
  }
  assert.throws(() => runtime.restoreSession(), /non-empty Uint8Array/);
  for (const extra of [{ model: 'other' }, { newSessionId: 'a'.repeat(24) }, { initialGoalJson: '' }, { persistTranscript: true }, { autoTitle: false }, { workspce: root }]) {
    assert.throws(() => runtime.restoreSession({ ...host, checkpoint: data, ...extra }), new RegExp(`no option ${Object.keys(extra)[0]}`));
  }
  const broken = Buffer.from(data);
  broken[broken.length >> 1] ^= 1;
  for (const checkpoint of [broken, data.subarray(0, data.length - 1), Buffer.from('not a checkpoint')]) {
    assert.throws(() => runtime.restoreSession({ ...host, checkpoint }), (error) => /^CHECKPOINT_/.test(error.code) && /session\.restore/.test(error.message));
  }
  assert.throws(() => runtime.restoreSession({ ...host, checkpoint: data, apiKey: '' }), { code: 'INVALID_ARGUMENT' });
  assert.equal(runtime.sessions.size, 0);
  const restored = runtime.restoreSession({ ...host, checkpoint: data, model: undefined });
  assert.equal(restored.describe().conversation.message_count, 4);
});

test('refused settings change nothing', { skip, timeout: TIMEOUT }, (t) => {
  runtimeChild(t, `
    for (const settings of [null, [], 'state', { stateDir: 1 }, { sessionsDir: 1 }, { logFile: null }, { logModules: [] }, { statedir: 'state' }]) {
      assert.throws(() => new Runtime({ tools: [], settings }), TypeError);
    }
    assert.throws(() => new Runtime({ tools: [], sessionsDir: 'a', settings: { sessionsDir: 'b' } }), /sessionsDir and settings.sessionsDir differ/);
    assert.throws(() => new Runtime({ tools: [], settings: { logLevel: 'loud' } }), /logLevel must be one of from_environment, debug, info, warn, error/);
    assert.throws(() => new Runtime({ tools: [], settings: { logStderr: false } }), /logStderr must be one of allowed, suppressed/);
    for (const settings of [{ logModules: 'agentcore:info' }, { logLevel: 'info', logModules: 'agentcore' }, { stateDir: 'state', logFile: 'missing/agent.log' }]) {
      assert.throws(() => new Runtime({ tools: [], settings }), (error) => error.code === 'INVALID_ARGUMENT');
    }
    new Runtime({ tools: [], settings: { stateDir: 'state', logLevel: 'error' } }).close();`);
  const { home } = runtimeChild(t, `
    new Runtime({ tools: [] }).close();
    assert.throws(() => new Runtime({ tools: [], settings: { stateDir: 'state' } }), (error) => error.code === 'INVALID_ARGUMENT');`);
  assert.equal(fs.existsSync(path.join(home, 'state')), false);
});

test('rev 37 transcript APIs, active session renameSession, autoTitle, and session_title_updated roundtrip', { skip, timeout: TIMEOUT }, (t) => {
  const root = workspace(t);
  const stateDir = path.join(root, 'state');
  const sessionsDir = path.join(root, 'sessions');
  const migrateSrc = path.join(root, 'legacy-src');
  const workDir = path.join(root, 'work');
  fs.mkdirSync(workDir, { recursive: true });
  fs.mkdirSync(migrateSrc, { recursive: true });

  const childScript = [
    "const assert = require('node:assert/strict');",
    `const metacodes = require(${JSON.stringify(path.resolve(__dirname, '..'))});`,
    `const { startMockProvider } = require(${JSON.stringify(path.resolve(__dirname, 'mock_provider.js'))});`,
    '(async () => {',
    "  assert.equal(metacodes.ABI_REVISION, 40);",
    "  const provider = await startMockProvider([['text', 'hello rev 37']]);",
    '  const events = [];',
    '  try {',
    '    const runtime = new metacodes.Runtime({ tools: [], sessionsDir: process.env.TEST_SESSIONS });',
    '    try {',
    "      const session = runtime.session('mock-model', {",
    "        baseUrl: provider.baseUrl, apiKey: 'test-key', workspace: process.env.TEST_WORKSPACE,",
    '        persistTranscript: true, autoTitle: false, extendedEvents: true,',
    '        onEvent: (event) => events.push(event),',
    '      });',
    "      const result = await session.run('node initial prompt');",
    "      assert.equal(result.transcriptOutcome, 'written');",
    '      const sid = session.describe().session_id;',
    "      const renamed = session.renameSession('Node Active Title');",
    '      assert.equal(renamed.session_id, sid);',
    "      assert.equal(renamed.title, 'Node Active Title');",
    "      assert.equal(renamed.custom_title, 'Node Active Title');",
    "      assert.equal(renamed.title_source, 'user');",
    "      assert.equal(renamed.display_label, 'Node Active Title');",
    '      session.pollEvents();',
    '      await new Promise(setImmediate);',
    "      const titleEvents = events.filter((e) => 'session_title_updated' in e).map((e) => e.session_title_updated);",
    '      assert.equal(titleEvents.length, 1);',
    '      assert.equal(titleEvents[0].session_id, sid);',
    "      assert.equal(titleEvents[0].title, 'Node Active Title');",
    "      assert.equal(titleEvents[0].title_source, 'user');",
    "      assert.equal('usage' in titleEvents[0], false);",
    "      assert.throws(() => runtime.renameSession({ cwd: process.env.TEST_WORKSPACE, session_id: sid, custom_title: 'Conflict' }), { code: 'LOGICAL_SESSION_CONFLICT' });",
    '      const contentId = session.describe().transcript.content_id;',
    '      session.close();',
    "      const listed = runtime.listSessions({ cwd: process.env.TEST_WORKSPACE, query: 'Node Active' });",
    '      assert.equal(listed.sessions.length, 1);',
    '      assert.equal(listed.sessions[0].session_id, sid);',
    "      assert.equal(listed.sessions[0].display_label, 'Node Active Title');",
    "      assert.equal(listed.sessions[0].title_source, 'user');",
    '      const resolved = runtime.resolveSessionId({ cwd: process.env.TEST_WORKSPACE, latest: true });',
    '      assert.equal(resolved.session_id, sid);',
    "      const cleared = runtime.renameSession({ cwd: process.env.TEST_WORKSPACE, session_id: sid, custom_title: '' });",
    "      assert.equal(cleared.custom_title, '');",
    "      assert.equal(cleared.title, 'node initial prompt');",
    "      assert.equal(cleared.title_source, 'guess');",
    '      const archived = runtime.setArchived({ cwd: process.env.TEST_WORKSPACE, session_id: sid, archived: true });',
    '      assert.deepEqual(archived, { session_id: sid, archived: true });',
    '      assert.equal(runtime.listSessions({ cwd: process.env.TEST_WORKSPACE }).sessions.length, 0);',
    '      assert.equal(runtime.listSessions({ cwd: process.env.TEST_WORKSPACE, include_archived: true }).sessions.length, 1);',
    '      const unarchived = runtime.setArchived({ cwd: process.env.TEST_WORKSPACE, session_id: sid, archived: false });',
    '      assert.equal(unarchived.archived, false);',
    '      const migrated = runtime.migrateSessions({ source_state_dir: process.env.TEST_MIGRATE_SRC, dry_run: true });',
    "      assert.equal(migrated.outcome, 'completed');",
    '      assert.deepEqual(migrated.migrated, []);',
    '      assert.deepEqual(migrated.failed, []);',
    '      const named = { cwd: process.env.TEST_WORKSPACE, session_id: sid };',
    '      const refusal = (error) => (thrown) => thrown.refusal.error === error;',
    "      assert.throws(() => runtime.deleteSession({ ...named, expected_content_id: 'none' }), refusal('content_changed'));",
    "      assert.throws(() => runtime.deleteSession({ ...named, expected_content_id: 'newest' }), refusal('invalid_content_id'));",
    '      assert.deepEqual(runtime.deleteSession({ ...named, expected_content_id: contentId }), { session_id: sid, deleted: true });',
    '      assert.equal(runtime.listSessions({ cwd: process.env.TEST_WORKSPACE }).sessions.length, 0);',
    '    } finally {',
    '      runtime.close();',
    '    }',
    '  } finally {',
    '    await provider.close();',
    '  }',
    '})().catch((err) => { console.error(err); process.exit(1); });',
  ].join('\n');

  const res = spawnSync(process.execPath, ['-e', childScript], {
    env: {
      ...process.env,
      METACODES_HOME: stateDir,
      TEST_SESSIONS: sessionsDir,
      TEST_MIGRATE_SRC: migrateSrc,
      TEST_WORKSPACE: workDir,
    },
    encoding: 'utf8',
    timeout: TIMEOUT,
  });
  assert.equal(res.status, 0, `stdout:\n${res.stdout}\nstderr:\n${res.stderr}`);
});

test('a saved session opens again with its history and keeps its id', { skip, timeout: TIMEOUT }, (t) => {
  runtimeChild(t, `
    const { startMockProvider } = require(process.env.TEST_SDK + '/test/mock_provider.js');
    (async () => {
      const provider = await startMockProvider([['text', 'first answer'], ['text', 'second answer']]);
      const runtime = new Runtime({ tools: [], sessionsDir: 'sessions' });
      const options = { baseUrl: provider.baseUrl, apiKey: 'test-key', workspace: '.' };
      const session = runtime.session('mock-model', { ...options, persistTranscript: true });
      await session.run('remember the number 4827');
      const id = session.describe().session_id;
      const cwd = process.cwd();
      assert.throws(() => runtime.session('mock-model', { ...options, savedSessionId: id }), { code: 'LOGICAL_SESSION_CONFLICT' });
      assert.equal(runtime.readMessages({ cwd, session_id: id }).total, 2);
      session.close();

      const page = runtime.readMessages({ cwd, session_id: id, offset: 0, limit: 1 });
      assert.equal(page.session_id, id);
      assert.equal(page.total, 2);
      assert.equal(page.messages.length, 1);
      assert.equal(page.messages[0].role, 'user');
      assert.match(JSON.stringify(page.messages[0].blocks), /remember the number 4827/);
      assert.equal(runtime.readMessages({ cwd, session_id: id, offset: page.next_offset }).messages[0].role, 'assistant');
      assert.throws(() => runtime.readMessages({ cwd, session_id: 'f'.repeat(24) }), (error) => error.code === 'INVALID_ARGUMENT');

      const reopened = runtime.session('mock-model', { ...options, savedSessionId: id });
      assert.equal(reopened.describe().session_id, id);
      const result = await reopened.run('which number was it?');
      assert.equal(result.text, 'second answer');
      assert.equal(result.transcriptOutcome, 'written');
      const sent = provider.requests[1].messages;
      assert.deepEqual(sent.map((message) => message.role), ['user', 'assistant', 'user']);
      assert.match(JSON.stringify(sent[0]), /remember the number 4827/);
      assert.match(JSON.stringify(sent[1]), /first answer/);
      reopened.close();
      assert.equal(runtime.readMessages({ cwd, session_id: id }).total, 4);
      assert.equal(runtime.listSessions({ cwd }).sessions.length, 1);
      runtime.close();
      await provider.close();
    })();`);
});

test('a savedSessionId that cannot be opened creates no session', { skip, timeout: TIMEOUT }, (t) => {
  const { home } = runtimeChild(t, `
    const runtime = new Runtime({ tools: [], sessionsDir: 'sessions' });
    const id = '0123456789abcdef01234567';
    const open = (options) => () => runtime.session('mock-model', { apiKey: 'test-key', workspace: '.', ...options });
    for (const savedSessionId of ['', null, 7]) assert.throws(open({ savedSessionId }), /savedSessionId must be a non-empty string/);
    assert.throws(open({ savedSessionId: id, newSessionId: id }), /cannot be used together/);
    assert.throws(open({ savedSessionId: id, persistTranscript: false }), /needs persistTranscript/);
    for (const savedSessionId of [id, '../escape']) assert.throws(open({ savedSessionId }), { code: 'INVALID_ARGUMENT' });
    assert.equal(runtime.sessions.size, 0);
    assert.deepEqual(runtime.listSessions({ cwd: process.cwd() }).sessions, []);
    runtime.close();`);
  assert.equal(fs.existsSync(path.join(home, 'escape')), false);
});

test('resolveSessionId exposes candidates on ambiguous and missing lookups without changing error messages', { skip, timeout: TIMEOUT }, (t) => {
  const root = workspace(t);
  const stateDir = path.join(root, 'state');
  const sessionsDir = path.join(root, 'sessions');
  const workDir = path.join(root, 'work');
  fs.mkdirSync(workDir, { recursive: true });

  const childScript = [
    "const assert = require('node:assert/strict');",
    `const metacodes = require(${JSON.stringify(path.resolve(__dirname, '..'))});`,
    `const { startMockProvider } = require(${JSON.stringify(path.resolve(__dirname, 'mock_provider.js'))});`,
    '(async () => {',
    "  const provider = await startMockProvider([['text', 'first reply'], ['text', 'second reply']]);",
    '  try {',
    '    const runtime = new metacodes.Runtime({ tools: [], sessionsDir: process.env.TEST_SESSIONS });',
    '    try {',
    '      const ids = [];',
    '      for (let i = 0; i < 2; i += 1) {',
    "        const session = runtime.session('mock-model', {",
    "          baseUrl: provider.baseUrl, apiKey: 'test-key', workspace: process.env.TEST_WORKSPACE,",
    '          persistTranscript: true, autoTitle: false,',
    '        });',
    "        const res = await session.run('Shared Candidate Title');",
    "        assert.equal(res.transcriptOutcome, 'written');",
    '        ids.push(session.describe().session_id);',
    '        session.close();',
    '      }',
    '      let ambiguous;',
    '      try {',
    "        runtime.resolveSessionId({ cwd: process.env.TEST_WORKSPACE, query: 'Shared Candidate Title' });",
    '      } catch (err) {',
    '        ambiguous = err;',
    '      }',
    '      assert.ok(ambiguous instanceof Error);',
    "      assert.equal(ambiguous.code, 'INVALID_ARGUMENT');",
    '      assert.equal(ambiguous.status, 1);',
    "      assert.equal(ambiguous.refusal.error, 'ambiguous_session');",
    '      assert.equal(ambiguous.message, `transcript.resolve_session_id failed: INVALID_ARGUMENT: ${ambiguous.diagnostic}`);',
    "      assert.ok(ambiguous.diagnostic.startsWith(\"error: --resume: 2 sessions match 'Shared Candidate Title':\\n\"));",
    '      assert.ok(Array.isArray(ambiguous.candidates));',
    '      assert.ok(ambiguous instanceof metacodes.AgentCoreError);',
    '      assert.equal(ambiguous.candidates.length, 2);',
    '      assert.deepEqual(ambiguous.candidates, ambiguous.refusal.candidates);',
    '      assert.deepEqual(new Set(ambiguous.candidates.map((c) => c.session_id)), new Set(ids));',
    '      for (const cand of ambiguous.candidates) {',
    "        assert.equal(cand.title, 'Shared Candidate Title');",
    "        assert.ok(typeof cand.display_label === 'string' && cand.display_label.includes('Shared Candidate Title'));",
    "        assert.equal(cand.source, 'metacodes');",
    "        assert.equal(cand.match_reason, 'raw_title');",
    "        assert.ok(typeof cand.last_modified_ns === 'number' && cand.last_modified_ns > 0);",
    "        assert.equal(cand.writer_product, 'metacodes-agentcore');",
    "        assert.equal(cand.creator_product, 'metacodes-agentcore');",
    '      }',
    '      let missing;',
    '      try {',
    "        runtime.resolveSessionId({ cwd: process.env.TEST_WORKSPACE, query: 'Missing Candidate Title' });",
    '      } catch (err) {',
    '        missing = err;',
    '      }',
    '      assert.ok(missing instanceof Error);',
    '      assert.ok(missing instanceof metacodes.AgentCoreError);',
    "      assert.equal(missing.code, 'INVALID_ARGUMENT');",
    '      assert.equal(missing.status, 1);',
    "      assert.equal(missing.refusal.error, 'no_matching_session');",
    "      assert.equal(missing.message, \"transcript.resolve_session_id failed: INVALID_ARGUMENT: error: --resume: no session matching 'Missing Candidate Title' (2 sessions in this directory). Run --resume in a terminal to pick one.\");",
    '      assert.deepEqual(missing.candidates, []);',
    '    } finally {',
    '      runtime.close();',
    '    }',
    '  } finally {',
    '    await provider.close();',
    '  }',
    '})().catch((err) => { console.error(err); process.exit(1); });',
  ].join('\n');

  const res = spawnSync(process.execPath, ['-e', childScript], {
    env: {
      ...process.env,
      METACODES_HOME: stateDir,
      TEST_SESSIONS: sessionsDir,
      TEST_WORKSPACE: workDir,
    },
    encoding: 'utf8',
    timeout: TIMEOUT,
  });
  assert.equal(res.status, 0, `stdout:\n${res.stdout}\nstderr:\n${res.stderr}`);
});
