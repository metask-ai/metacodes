import {
  AgentCoreError, CheckpointLimits, CompactResult, DurableBudgetProfile, Goal, ImportProgress, RunResult, Runtime, Session,
  SkillInput, SkillPolicy,
} from '../index';

export function submit(session: Session, input: string): number {
  return session.submit(input, 42n);
}

export function cancel(session: Session): void {
  session.abortCompact(7n);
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
    if (error instanceof AgentCoreError) return error.refusal;
    throw error;
  }
}
