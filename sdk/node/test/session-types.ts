import {
  AgentCoreError, CheckpointLimits, CompactResult, DurableBudgetProfile, ImportProgress, Runtime, Session,
} from '..';

export function submit(session: Session, input: string): number {
  return session.submit(input, 42n);
}

export function cancel(session: Session): void {
  session.abortCompact(7n);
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
  const exported = await runtime.exportSession({ sessionId, cwd, destDir });
  const size: bigint = exported.files.reduce((sum, file) => sum + file.bytes, 0n);
  const path = exported.destDir + '/transcript.jsonl';
  const copyId = 'session-copy';
  const reading = runtime.importSession({ cwd, path, copyId, source: 'metacodes', reportId: 'abc' });
  const progress: ImportProgress = runtime.importProgress({ copyId });
  const remaining = progress.state === 'running' && progress.bytesTotal !== null
    ? progress.bytesTotal - progress.bytesDone : null;
  try {
    const imported = await reading;
    const copy = runtime.session('mock-model', { workspace: cwd, savedSessionId: imported.sessionId, runJournalMode: 'durable_workspace' });
    return { copy, remaining, size, missing: imported.toolResults?.missing };
  } catch (error) {
    if (error instanceof AgentCoreError) return error.refusal;
    throw error;
  }
}
