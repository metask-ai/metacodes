import {
  AgentCoreError, CheckpointLimits, CompactResult, DurableBudgetProfile, Goal, ImportProgress, RunResult, Runtime, Session,
  HostStreamTool, McpApplyReport, McpConnector, McpSelection, McpServer, SessionCandidate, SkillInput, SkillPolicy, TeamConfig,
} from '../index';

export function submit(session: Session, input: string): number {
  return session.submit(input, 42n);
}

export function cancel(session: Session): void {
  session.abortCompact(7n);
}

export function hostToolsAndTeams(root: string, bytes: Uint8Array, memberLease: string, leadSessionId: string) {
  const stream: HostStreamTool<{ offset: number }> = {
    name: 'Stream',
    async handler({ offset }, { signal, sink, runId, jobId }) {
      const limit: bigint = sink.maxBytes;
      if (signal.aborted || BigInt(bytes.length) > limit) return { status: 'rejected' };
      const status = sink.write(bytes.subarray(offset));
      if (status !== 'ok') return { status: 'failed', detail: `${runId} ${jobId} ${status}` };
      return { status: 'ok', media: 'binary' };
    },
  };
  const runtime = new Runtime({
    hostStreamTools: [stream], processPlugins: [{ layer: 'project', root }],
    enableTeams: true, progressUpdates: true,
    settings: {
      modelPrices: [{ model: 'mock-model', inputPerMtok: 1.5, outputPerMtok: 3, cacheReadPerMtok: 0.25, cacheWritePerMtok: 2 }],
      installLayout: 'release', signalPolicy: 'sigpipe_ignored', telemetry: 'on', kgServiceExecutable: '', writerProduct: 'node-app',
    },
  });
  const lead = runtime.session('mock-model', { team: { role: 'lead' }, workspaceHome: root, tools: ['TeamCreate', 'SpawnTeammate'] });
  const { team } = lead.describeTeam();
  const { spawn } = lead.takeSpawn();
  if (!team || !spawn) return;
  const membership: TeamConfig = { role: 'member', teamName: team.name, memberName: spawn.name, leadSessionId, memberLease };
  const member = runtime.session(spawn.model ?? lead.model, { team: membership, workspaceHome: root, tools: ['SendMessage', 'Stream'] });
  const delivered: number = lead.deliverMessage({ to: spawn.name, text: spawn.prompt }).delivered;
  const lease: string | null = member.readInbox({}).messages[0].lease_id;
  const input: string | null = member.pollTeam().input;
  const checkpoint = member.exportState().data;
  member.close();
  const restored = runtime.restoreSession({ checkpoint, team: membership, workspaceHome: root });
  return { delivered, lease, input, restored };
}

export async function hostMcp(workspace: string, bytes: Uint8Array) {
  type Connection = { era: string };
  const connector: McpConnector<Connection> = {
    async open({ requestedEra }) {
      return { status: 'ok', connection: { era: requestedEra } };
    },
    async request({ signal, connection, requestJson }) {
      if (signal.aborted) return { status: 'cancelled' };
      if (!requestJson || !connection.era) return { status: 'fatal' };
      return { status: 'response', httpStatus: 0, body: bytes };
    },
    async requestToolStream({ sink }) {
      if (BigInt(bytes.length) > sink.maxBytes) return 'server_error';
      return sink.write(bytes) === 'ok' ? 'response' : 'fatal';
    },
    notify({ notificationJson }) { return notificationJson ? 'ok' : 'failed'; },
    async close(connection) { connection.era = ''; },
  };
  const server: McpServer<Connection> = {
    namespace: 'demo', transport: 'stdio', negotiationPolicy: 'auto',
    serverBindingIdentity: new Uint8Array(32).fill(1), configurationFingerprint: new Uint8Array(32).fill(2),
    clientName: 'demo', clientVersion: '1', timeoutMs: 1000, connector,
  };
  const runtime = new Runtime({
    mcpServers: [server], mcpCatalogLimits: { maxServers: 1n, maxNamespaceBytes: 24n, maxIssues: 16n },
  });
  const generation: bigint = await runtime.refreshMcp();
  const tool = runtime.describeMcp().tools[0];
  const mcpSelection: McpSelection = { selectors: [{ serverBindingIdentity: server.serverBindingIdentity, toolName: tool.canonical_name }] };
  const session = runtime.session('mock-model', { workspace, mcpSelection });
  const report: McpApplyReport = await runtime.applyMcpConfiguration({ desiredRevision: 1n, servers: [server] });
  if (report.disposition === 'applied') session.updateMcpSelection({ selectors: [] });
  const { data } = session.exportCheckpoint();
  session.close();
  runtime.restoreSession({ workspace, checkpoint: data, mcpSelection });
  runtime.close();
  return report.catalogGeneration - generation;
}

export async function skillsAndGoals(runtime: Runtime, workspace: string) {
  const { catalog, descriptor } = await runtime.resolveWorkspaceSkillCatalog({
    workspaceRoot: workspace, workspaceHome: workspace, workspaceEpoch: 'v1',
    additionalSources: [{ scope: 'workspace', root: workspace + '/extra', sourceInstanceId: 'extra', priority: -1 }],
  });
  const skillId = descriptor.skills[0].skill_id;
  const skillPolicy: SkillPolicy = { grantedSkillIds: [skillId], grantedSkillStates: ['user_invocable_only'] };
  const options = { workspace, workspaceHome: workspace, skillCatalog: catalog, skillPolicy };
  const session = runtime.session('mock-model', options);
  session.bindSkillPolicy(skillPolicy);
  const input: SkillInput = { skillId, catalogRevision: descriptor.catalog_revision, argumentsJson: '{"values":["src"]}' };
  const result: RunResult = await session.runSkill(input, { runId: 1n });
  session.setGoal({ objective: 'review', tokenBudget: 9007199254740993n });
  const { data } = session.exportCheckpoint();
  session.close();
  const restored = runtime.restoreSession({ ...options, checkpoint: data });
  const enabled: number | undefined = restored.restoreReport?.skill.restored_enabled;
  restored.bindSkillPolicy(skillPolicy, catalog);
  runtime.releaseSkillCatalog(catalog);
  await restored.continueGoal({ contextBlocks: [{ label: 'target', text: 'main' }] });
  const goal: Goal | null = restored.getGoal().goal;
  const used: number | undefined = goal?.tokens_used;
  restored.updateGoal({ objective: 'report', tokenBudget: 0n, action: 'pause' });
  restored.clearGoal();
  restored.close();
  const { states } = runtime.setSkillOverrides({ workspace_root: workspace, changes: [{ name: 'review', state: 'name-only' }] });
  return { result, used, enabled, visible: states[0].model_invocable };
}

export async function sessionControls(runtime: Runtime, session: Session, durableBudget: DurableBudgetProfile) {
  await session.run('start', { runId: 12n, timeContext: 'utc_offset', utcOffsetMinutes: 480 });
  session.updatePermissionRules({ ask: ['Read'], deny: ['Write'] });
  const summary: Promise<CompactResult> = session.compact(7n);
  const result = await summary;
  const saved: bigint = result.beforeContextTokens - result.afterContextTokens;
  const limits: CheckpointLimits = { hardBytes: 67108864n, chunkBytes: 65536 };
  const { data } = session.exportState({ limits });
  session.close();
  const restored = runtime.restoreSession({ checkpoint: data, limits, durableBudget, runJournalMode: 'ephemeral' });
  await restored.continueHistory({ runId: 13n, timeContext: 'off' });
  return { saved, checkpoint: restored.exportCheckpoint({ limits }) };
}

export async function copySession(runtime: Runtime, sessionId: string, cwd: string, destDir: string) {
  const exported = await runtime.exportSession({ session_id: sessionId, cwd, dest_dir: destDir });
  const size: number = exported.files.reduce((sum, file) => sum + file.bytes, 0);
  const path = exported.dest_dir + '/transcript.jsonl';
  const copy_id = 'session-copy';
  const reading = runtime.importSession({ cwd, path, copy_id, source: 'metacodes', report_id: 'abc' });
  const progress: ImportProgress = runtime.importProgress({ copy_id });
  const remaining: number | null = progress.state === 'running' && progress.bytes_total !== null
    ? progress.bytes_total - progress.bytes_done : null;
  try {
    const imported = await reading;
    const copy = runtime.session('mock-model', { workspace: cwd, savedSessionId: imported.session_id, runJournalMode: 'durable_workspace' });
    const missing: number | undefined = imported.tool_results?.missing;
    return { copy, remaining, size, missing };
  } catch (error) {
    if (error instanceof AgentCoreError) {
      const candidates: SessionCandidate[] = error.candidates;
      if (candidates.length > 0) return candidates[0].session_id;
      return error.refusal;
    }
    throw error;
  }
}
