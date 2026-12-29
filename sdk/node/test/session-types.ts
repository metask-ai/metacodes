import {
  AgentCoreError, CheckpointLimits, CompactResult, DurableBudgetProfile, ImportProgress, Runtime, Session,
} from '../index';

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
