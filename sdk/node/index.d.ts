// Type declarations for the `metacodes` Node package (index.js).

export const ABI_REVISION: number;
export const ABORT_USER_REQUEST: 1;
export const ABORT_TIMEOUT: 2;
export const PERMISSION_MODE_NAMES: Readonly<Record<number, string>>;
export function permissionModeCode(name: string): number | null;
export const BUILTIN_TOOLS: readonly string[];
export const DEFAULT_TOOLS: readonly string[];

export type WaitNoticeKind =
  | 'waiting_head'
  | 'retrying_head_timeout'
  | 'waiting_body'
  | 'unreachable'
  | 'connection_dropped'
  | 'service_busy';

export type RetryReason =
  | 'connection_failed'
  | 'dns_failed'
  | 'head_timeout'
  | 'tls_failed'
  | 'rate_limited'
  | 'overloaded'
  | 'server_error'
  | 'stream_interrupted';

export interface WaitNoticeEvent {
  seq: number;
  active: boolean;
  kind: WaitNoticeKind;
  elapsed_ms: number;
  remaining_delay_ms: number;
  attempt: number;
  max: number;
  reason: RetryReason | null;
  leave_recovery_note: boolean;
  outage_elapsed_ms: number;
}

export interface RetryNoticeEvent {
  attempt: number;
  next_attempt: number;
  max: number;
  delay_ms: number;
  outage_elapsed_ms: number;
  retracted_visible_output: boolean;
  reason: RetryReason;
}

export interface RetryAttemptEvent {
  attempt: number;
  max: number;
  outage_elapsed_ms: number;
  reason: RetryReason;
}

/** One AgentCore observation event: a single key (the tag) and its payload. */
export type AgentEvent = Record<string, unknown> & {
  retry_notice?: RetryNoticeEvent;
  wait_notice?: WaitNoticeEvent;
  retry_attempt?: RetryAttemptEvent;
  teamwork_snapshot?: TeamworkSnapshot;
  teamwork_event?: { change: TeamworkChange; snapshot: TeamworkSnapshot };
  request_overrides_unsent?: RequestOverridesUnsent;
  session_title_updated?: SessionTitleUpdated;
  goal_updated?: Goal;
};
export interface SessionTitleUpdated {
  session_id: string;
  title: string;
  display_label: string;
  title_source: 'user' | 'auto' | 'guess';
  usage?: {
    input_tokens: number;
    output_tokens: number;
    cost_usd: number;
  };
}
export interface RequestOverridesUnsent {
  fields: Array<'temperature' | 'top_p' | 'prompt_cache_key' | 'parallel_tool_calls' | 'response_format'>;
  protocol: 'anthropic_messages' | 'openai_chat' | 'openai_responses' | 'gemini_generate_content' | 'bedrock_converse';
  message: string;
}
export interface TeamworkSnapshot {
  run_id: string;
  goal: string;
  phase: string;
  done: number;
  total: number;
  seats: Array<{ id: string; role: string; harness: string; status: string }>;
  budget: { cap_usd: number; spent_usd: number };
  audit: { used: number; max: number; last: string | null };
  candidates: Array<{ candidate: number; status: string }>;
}
export type TeamworkChange =
  | { kind: 'seat'; seat: string; from: string | null; to: string }
  | { kind: 'phase'; from: string; to: string };
export type InputPart = { kind: 'text'; text: string } | { kind: 'image'; mediaType: string; data: string };

export interface ToolCallContext {
  sessionId: string;
  runId: bigint;
  jobId: string | null;
  signal: AbortSignal;
}

export class ToolError extends Error {
  constructor(message?: string, options?: { cause?: unknown });
}

export const UI_CANCELLED: 3;
export const UI_UNRENDERABLE: 4;

export interface Tool<Args = Record<string, unknown>> {
  name: string;
  description: string;
  inputSchema: Record<string, unknown>;
  handler: (args: Args, context: ToolCallContext) => unknown | Promise<unknown>;
}

export interface HostResultSink {
  readonly maxBytes: bigint;
  write(chunk: Uint8Array): 'ok' | 'aborted' | 'too_large' | 'failed' | 'closed';
}

export type HostStreamResult =
  | { status: 'ok'; media: 'text_utf8' | 'json' | 'binary'; detail?: never }
  | { status: 'failed' | 'rejected'; detail?: string; media?: never }
  | { status: 'fatal'; detail?: never; media?: never };

export interface HostStreamTool<Args = Record<string, unknown>> {
  name: string;
  description?: string;
  inputSchema?: Record<string, unknown>;
  handler: (args: Args, context: ToolCallContext & { sink: HostResultSink }) => HostStreamResult | Promise<HostStreamResult>;
}

export interface ProcessPluginSource {
  layer: 'builtin' | 'personal' | 'project' | 'session' | 'managed';
  root: string;
}

export function tool<Args = Record<string, unknown>>(spec: {
  name: string;
  description?: string;
  inputSchema?: Record<string, unknown>;
  handler: (args: Args, context: ToolCallContext) => unknown | Promise<unknown>;
}): Tool<Args>;

export class UiRequest {
  readonly kind: 'permission' | 'ask_question';
  readonly data: Record<string, any>;
  readonly reason: string | undefined;
  readonly toolServer: string | undefined;
  readonly signal: AbortSignal;
  allowOnce(): object;
  allowSession(): object;
  denyOnce(): object;
  denySession(): object;
  answer(...values: string[][]): object;
}

/**
 * Why a Run stopped with `stopReason === 'api_error'`. `code` is the upstream's
 * identifier exactly as sent; the SDK attaches no meaning to it. `message` is
 * safe to display: redacted and bounded.
 */
export interface ModelError {
  run_id: number;
  category:
    | 'authentication' | 'permission' | 'payment_required' | 'not_found' | 'invalid_request'
    | 'context_window' | 'rate_limited' | 'overloaded' | 'server_error' | 'timeout'
    | 'connection' | 'stream_interrupted' | 'output_limit' | 'unexpected_html' | 'unknown';
  code: string | null;
  type: string | null;
  message: string;
  http_status: number | null;
  request_id: string | null;
  retry: 'retryable' | 'not_retryable' | 'unknown';
  retry_after_ms: number | null;
  attempts: number;
  truncated: boolean;
  synthetic_message: boolean;
  elapsed_ms: number;
}

export interface ContextBlock {
  label: string;
  text: string;
}

export interface RunResult {
  runId: bigint;
  text: string;
  stopReason: string;
  turns: number;
  toolCalls: number;
  usage: {
    input_tokens: number;
    output_tokens: number;
    cache_read_input_tokens: number;
    cache_creation_input_tokens: number;
  };
  segments: { disposition: string; group: number; text: string }[];
  inputAccepted: number;
  inputAdopted: number;
  /** Set exactly when the Run stopped on the model; null otherwise. */
  modelError: ModelError | null;
  transcriptOutcome: 'none' | 'written' | 'failed';
  transcriptError:
    | 'permission_denied' | 'no_space' | 'path_not_found'
    | 'path_too_long' | 'lock_busy' | 'out_of_memory' | 'io_error' | 'unsupported_format' | null;
  checkpointOutcome: 'none' | 'budget_exhausted' | 'resource_limit';
  compactionRecommended: boolean;
  durableUsageBytes: bigint;
  requiredCheckpointBytes: bigint;
}

export interface SessionCandidate extends Record<string, unknown> {
  session_id: string;
  display_label: string;
  source: string;
  match_reason: string;
  title: string;
  last_modified_ns: number;
  writer_product: string;
  creator_product: string;
}

export class AgentCoreError extends Error {
  readonly code: string;
  readonly status: number;
  readonly diagnostic: string;
  readonly refusal?: Record<string, unknown>;
  readonly candidates: SessionCandidate[];
}

export interface CompactResult {
  outcome: 'compacted' | 'no_change' | 'degraded' | 'aborted';
  beforeContextTokens: bigint;
  afterContextTokens: bigint;
  inputTokens: bigint;
  outputTokens: bigint;
  cacheReadInputTokens: bigint;
  cacheCreationInputTokens: bigint;
  windowTokens: bigint;
  manualCompactThreshold: bigint;
  transcriptOutcome: RunResult['transcriptOutcome'];
  transcriptError: RunResult['transcriptError'];
  diagnostic: string;
}

export interface DurableBudgetProfile {
  hardBytes: bigint;
  softBytes: bigint;
  inputCapBytes: bigint;
  providerRequestCapBytes: bigint;
  providerResultCapBytes: bigint;
  toolResultCapBytes: bigint;
  mcpResultCapBytes: bigint;
  auditReserveBytes: bigint;
  terminalReserveBytes: bigint;
}

export interface CheckpointLimits {
  hardBytes?: bigint;
  maxSectionBytes?: bigint;
  maxStringBytes?: bigint;
  maxMessages?: bigint;
  maxBlocksPerMessage?: bigint;
  chunkBytes?: number;
}

export interface ModelCapability {
  model: string;
  imageInput?: boolean;
  maxInputTokens?: number;
  maxTokens?: number;
}

export interface WebSearchBackend {
  baseUrl: string;
  model?: string;
  apiKey?: string;
  authScheme?: string;
}

export type PromptProfileEntry =
  | { op: 'add'; id: string; text: string; order?: number; interpolate?: boolean }
  | { op: 'replace'; id: string; text: string; order?: 0; interpolate?: boolean }
  | { op: 'remove'; id: string; text?: ''; order?: 0; interpolate?: false };

export type UiAnswer = object | typeof UI_CANCELLED | typeof UI_UNRENDERABLE | null | undefined;

export type SkillScope = 'user' | 'workspace';
export type SkillState = 'on' | 'name_only' | 'user_invocable_only' | 'off';
export type SkillOverrideState = 'on' | 'name-only' | 'user-invocable-only' | 'off';

export interface SkillSource {
  scope: SkillScope;
  root: string;
  sourceInstanceId: string;
  priority?: number;
  skillNamespace?: string;
}

export interface SkillCatalogQuery {
  workspaceRoot: string;
  workspaceHome?: string;
  workspaceEpoch?: string;
  additionalSources?: readonly SkillSource[];
  defaultUserSourcePriority?: number;
  defaultWorkspaceSourcePriority?: number;
}

declare const catalogHandle: unique symbol;
export interface SkillCatalog {
  readonly [catalogHandle]: true;
}

export interface SkillDescriptor {
  skill_id: string;
  skill_policy_key: string;
  invocation_name: string;
  source: { provider_id: string; source_scope: SkillScope; source_instance_id: string; contribution_id: string };
  content_revision: string;
  display_name: string;
  description: string;
  argument_hint: string;
  user_invocable: boolean;
  argument_schema: { schema: 'metask.skill-arguments/v1'; max_values: number; names: string[] };
}

export interface SkillCatalogDescriptor {
  schema: 'metask.skill-catalog/v1';
  catalog_scope_id: string;
  catalog_revision: string;
  health: 'healthy' | 'degraded';
  skills: SkillDescriptor[];
  issues: Array<{
    kind: 'invalid' | 'unavailable' | 'conflict';
    code: 'invalid_definition' | 'source_conflict' | 'invalid_resource' | 'invalid_invocation_name';
    reason: 'file_too_large' | 'skill_too_large' | 'too_many_files' | 'too_many_entries' | 'directory_too_deep'
      | 'path_too_long' | 'unsupported_entry' | 'resource_unavailable' | 'resource_changed' | null;
    skill_policy_key: string | null;
    provider_id: string;
    source_scope: SkillScope;
    source_instance_id: string;
  }>;
}

export interface SkillPolicy {
  grantedSkillIds: readonly string[];
  grantedSkillStates?: readonly SkillState[];
}

export interface SkillInput {
  skillId: string;
  catalogRevision: string;
  argumentsJson?: string;
}

export interface SkillOverridesRequest extends Record<string, unknown> {
  workspace_root: string;
  changes?: readonly { name: string; state: SkillOverrideState }[];
  names?: readonly string[];
}

export interface SkillOverridesResult extends Record<string, unknown> {
  settings_path: string | null;
  states: { name: string; state: SkillOverrideState; model_invocable: boolean; user_invocable: boolean }[];
}

export interface Goal {
  id: string;
  objective: string;
  status: 'active' | 'paused' | 'blocked' | 'usage_limited' | 'budget_limited' | 'complete';
  token_budget: number | null;
  tokens_used: number;
  time_used_ms: number;
  created_at_ms: number;
  updated_at_ms: number;
}

export interface GoalSet {
  objective: string;
  tokenBudget?: bigint;
}

export interface GoalUpdate {
  objective?: string;
  tokenBudget?: bigint;
  action?: 'pause' | 'activate' | 'complete' | 'block';
}

export interface McpCatalogLimits {
  maxServers: bigint;
  maxNamespaceBytes: bigint;
  maxIssues: bigint;
}

export interface McpProtocolLimits {
  maxFrameBytes: bigint;
  maxTools: bigint;
  maxToolNameBytes: bigint;
  maxTextBytes: bigint;
  maxSchemaBytes: bigint;
  maxJsonDepth: bigint;
  maxJsonNodes: bigint;
  maxCursorBytes: bigint;
  maxVersions: bigint;
}

export type McpOpenFailure = 'timeout' | 'network_error' | 'auth_error' | 'server_error' | 'child_exit' | 'fatal';
export type McpExchangeFailure = McpOpenFailure | 'cancelled' | 'indeterminate';
export type McpOpenResult<C> = { status: 'ok'; connection: C } | { status: McpOpenFailure };
export type McpResponse = { status: 'response'; httpStatus: number; body: Uint8Array } | { status: McpExchangeFailure };
export interface McpRequest<C> {
  connection: C;
  requestJson: string;
  timeoutMs: number;
  signal: AbortSignal;
}
export interface McpResultSink extends HostResultSink {}
type McpCallback<T> = T | Promise<T>;
export interface McpConnector<C = unknown> {
  open(options: {
    purpose: 'disposable_probe' | 'actual';
    requestedEra: '2026-07-28' | '2025-11-25' | '2025-06-18';
    timeoutMs: number;
  }): McpCallback<McpOpenResult<C>>;
  request(options: McpRequest<C>): McpCallback<McpResponse>;
  requestToolStream(options: McpRequest<C> & { sink: McpResultSink }): McpCallback<'response' | McpExchangeFailure>;
  notify(options: { connection: C; notificationJson: string; timeoutMs: number; signal: AbortSignal }): McpCallback<'ok' | 'failed'>;
  close(connection: C): McpCallback<void>;
}

export interface McpServer<C = unknown> {
  transport: 'stdio' | 'streamable_http';
  negotiationPolicy: 'auto' | 'modern_only' | 'legacy_only' | 'legacy_2025_06_only';
  serverBindingIdentity: Uint8Array;
  namespace: string;
  clientName: string;
  clientVersion: string;
  timeoutMs: number;
  connector: McpConnector<C>;
  protocolLimits?: McpProtocolLimits;
  configurationFingerprint: Uint8Array;
}

export interface McpConfiguration {
  desiredRevision: bigint;
  servers: readonly McpServer[];
}
export interface McpApplyReport {
  disposition: 'applied' | 'superseded' | 'rejected';
  desiredRevision: bigint;
  activeRevision: bigint;
  catalogGeneration: bigint;
}
export interface McpSelector {
  serverBindingIdentity: Uint8Array;
  toolName: string;
}
export interface McpSelection {
  selectors: readonly McpSelector[];
}

export interface McpCatalog extends Record<string, unknown> {
  schema: 'agentcore.mcp-catalog/v1';
  catalog_generation: number;
  desired_revision: number;
  active_revision: number;
  convergence: 'converged' | 'rejected';
  catalog_fingerprint: string;
  servers: Array<{
    server_binding_identity: string;
    namespace: string;
    negotiated_protocol: string;
    server_fingerprint: string;
    cache_scope: string;
    fresh: boolean;
    ttl_remaining_ms: number;
    tool_offset: number;
    tool_count: number;
  }>;
  tools: Array<{
    server_binding_identity: string;
    canonical_name: string;
    schema_fingerprint: string;
    permission_binding: string;
  }>;
  issues: Array<{
    issue_id: string;
    server_binding_identity: string;
    tool_name: string | null;
    kind: string;
    detail: string;
  }>;
}

export type TeamConfig =
  | { role: 'lead'; teamName?: string }
  | { role: 'member'; teamName: string; memberName: string; leadSessionId: string; memberLease: string };

export interface TeamSpawn {
  name: string;
  prompt: string;
  agent_type: string | null;
  effort: string | null;
  model: string | null;
}

export interface TeamDescription {
  name: string;
  role: 'lead' | 'member';
  members: Array<{ name: string; session_id: string; lease_id: string; status: 'active' | 'idle' }>;
  pending_spawns: TeamSpawn[];
}

export interface TeamMessage {
  from: string;
  text: string;
  summary: string | null;
  timestamp: string;
  session_id: string | null;
  lease_id: string | null;
}

export interface SessionOptions {
  provider?: 'anthropic' | 'openai' | 'gemini' | 'bedrock';
  apiKey?: string;
  /** Full endpoint; empty means the provider's official one, or Metask's for `anthropic`. */
  baseUrl?: string;
  workspace?: string;
  workspaceHome?: string;
  skillCatalog?: SkillCatalog;
  skillPolicy?: SkillPolicy;
  mcpSelection?: McpSelection;
  team?: TeamConfig;
  newSessionId?: string;
  /** Opens this saved session of `workspace` instead of a fresh one; implies `persistTranscript`. */
  savedSessionId?: string;
  initialGoalJson?: string;
  persistTranscript?: boolean;
  autoTitle?: boolean;
  syncGate?: boolean;
  diagnosticEvents?: boolean;
  extendedEvents?: boolean;
  backgroundHostTools?: boolean;
  durableBudget?: DurableBudgetProfile;
  runJournalMode?: 'ephemeral' | 'durable_workspace';
  hasPendingInput?: (run: { sessionId: string; runId: bigint }) => boolean;
  tools?: string[];
  permissionMode?: 'default' | 'acceptEdits' | 'accept_edits' | 'accept-edits' | 'auto' | 'dontAsk' | 'dont_ask' | 'dont-ask' | 'bypassPermissions' | 'bypass_permissions' | 'bypass-permissions' | 'prompt' | 'bypass' | 'full_access' | 'full-access';
  shell?: 'disabled' | 'sandboxed' | 'unrestricted';
  openaiProtocol?: 'chat_completions' | 'responses';
  allow?: string[];
  ask?: string[];
  deny?: string[];
  modelCapabilities?: readonly ModelCapability[];
  /** Edits to the named sections of the system prompt, in order. */
  promptProfile?: readonly PromptProfileEntry[] | null;
  webSearch?: WebSearchBackend;
  onEvent?: (event: AgentEvent) => void;
  onUiRequest?: (request: UiRequest) => UiAnswer | Promise<UiAnswer>;
}

export interface Checkpoint {
  data: Uint8Array;
  checkpointGeneration: bigint;
  /** SHA-256 of the checkpoint, in hex. */
  digest: string;
}

/** What `runtime.session()` takes, without what the checkpoint itself holds. */
export type RestoreOptions = Pick<SessionOptions,
  | 'provider' | 'apiKey' | 'baseUrl' | 'workspace' | 'workspaceHome'
  | 'diagnosticEvents' | 'extendedEvents' | 'backgroundHostTools' | 'hasPendingInput' | 'tools' | 'permissionMode'
  | 'shell' | 'openaiProtocol' | 'allow' | 'ask' | 'deny' | 'modelCapabilities' | 'webSearch' | 'onEvent' | 'onUiRequest'
  | 'durableBudget' | 'runJournalMode' | 'skillCatalog' | 'skillPolicy' | 'mcpSelection' | 'team'
> & { checkpoint: Uint8Array; limits?: CheckpointLimits };

export type RestoreReport = Record<string, unknown> & {
  health: 'complete' | 'degraded';
  session_id: string;
  checkpoint_generation: number;
  skill: {
    disposition: 'not_bound' | 'restored' | 'narrowed' | 'unavailable' | 'changed';
    checkpoint_enabled: number;
    restored_enabled: number;
    invalidated: number;
  };
};

export interface RunConstraints {
  policy?: Record<string, unknown> | null;
  journal?: boolean | null;
  project_rules?: boolean | null;
  progress_updates?: boolean | null;
  allowed_tools?: string[] | null;
}

export interface RequestBound {
  sessionId: string;
  runId: bigint;
  maxInputTokens: bigint;
  maxOutputTokens: bigint;
}

export interface RunOptions {
  runId?: bigint;
  timeContext?: 'system' | 'utc_offset' | 'off';
  utcOffsetMinutes?: number;
  constraints?: RunConstraints | null;
  requestGate?: ((bound: RequestBound) => boolean) | null;
  contextBlocks?: readonly ContextBlock[];
  maxTurns?: number;
  /** Revision 28: re-issues after a broken-off stream, beyond each request's own one (#461), 0 to 8 (default 0). */
  streamRetryBudget?: number;
  onEvent?: (event: AgentEvent) => void;
}

export type AbortReason = typeof ABORT_USER_REQUEST | typeof ABORT_TIMEOUT;
export type AbortStatus = 'OK' | 'STALE_RUN' | 'TOO_LATE' | 'INVALID_STATE' | 'BUSY' | 'SESSION_HANDOFF_IN_PROGRESS';

export interface EventStream extends AsyncIterable<AgentEvent> {
  result: Promise<RunResult>;
  abort(reason?: AbortReason | object): AbortStatus;
}

export class Session {
  readonly runtime: Runtime;
  /** The library's report on a session `restoreSession()` made; null for any other. */
  readonly restoreReport: RestoreReport | null;
  model: string;
  run(prompt: string | readonly InputPart[], options?: RunOptions): Promise<RunResult>;
  stream(prompt: string | readonly InputPart[], options?: RunOptions): EventStream;
  abort(reason?: AbortReason | object): AbortStatus;
  abortShell(operationId: number): void;
  submit(text: string, inputId?: bigint): number;
  compact(operationId?: bigint): Promise<CompactResult>;
  abortCompact(operationId?: bigint): void;
  updatePermissionRules(rules: Pick<SessionOptions, 'allow' | 'ask' | 'deny'>): void;
  updateMcpSelection(selection: McpSelection): void;
  /** Revision 25: replace the provider credential in place, also mid-Run. */
  updateCredential(apiKey: string): void;
  describe(): Record<string, unknown>;
  describeTeam(): { team: TeamDescription | null };
  pollTeam(): { input: string | null };
  deliverMessage(request: { to: string; text: string; summary?: string | null }): { to: string; delivered: number };
  readInbox(request?: Record<string, unknown>): { owner: string; messages: TeamMessage[] };
  takeSpawn(request?: Record<string, unknown>): { spawn: TeamSpawn | null };
  renameSession(customTitle: string): Record<string, unknown>;
  handoff(request: Record<string, unknown>): Record<string, unknown>;
  setRunPolicy(policy: Record<string, unknown>): Record<string, unknown>;
  abortTeamworkInterview(runId: string): void;
  listJobs(): Record<string, unknown>;
  listTasks(): Record<string, unknown>;
  stopBackgroundWork(): void;
  stopBackgroundWorkAsync(): Promise<void>;
  closeAsync(): Promise<void>;
  pollEvents(): void;
  appendInput(input: string | readonly InputPart[]): void;
  continueHistory(options?: Omit<RunOptions, 'contextBlocks'>): Promise<RunResult>;
  bindSkillPolicy(policy: SkillPolicy, catalog?: SkillCatalog): void;
  runSkill(input: SkillInput, options?: RunOptions): Promise<RunResult>;
  getGoal(): { goal: Goal | null };
  setGoal(request: GoalSet): void;
  updateGoal(request: GoalUpdate): void;
  clearGoal(): void;
  continueGoal(options?: RunOptions): Promise<RunResult>;
  exportCheckpoint(options?: { limits?: CheckpointLimits }): Checkpoint;
  exportState(options?: { limits?: CheckpointLimits }): Checkpoint;
  setModel(model: string): void;
  /** Replaces the prompt profile while no Run is active; null clears it. */
  setPromptProfile(profile: readonly PromptProfileEntry[] | null): void;
  setPermissionMode(mode: NonNullable<SessionOptions['permissionMode']>): void;
  /** Revision 27: drop the user message at a 1-based position and everything after it. */
  rewindToUserMessage(position: number): void;
  close(): void;
}

export interface ModelPrice {
  model: string;
  inputPerMtok: number;
  outputPerMtok: number;
  cacheReadPerMtok: number;
  cacheWritePerMtok: number;
}

export interface RuntimeSettings {
  stateDir?: string;
  sessionsDir?: string;
  logLevel?: 'from_environment' | 'debug' | 'info' | 'warn' | 'error';
  logModules?: string;
  logFile?: string;
  logStderr?: 'allowed' | 'suppressed';
  modelPrices?: readonly ModelPrice[];
  installLayout?: 'development' | 'release';
  signalPolicy?: 'default' | 'sigpipe_ignored';
  telemetry?: 'off' | 'on';
  kgServiceExecutable?: string;
  writerProduct?: string;
}

export interface ExportSessionResult extends Record<string, unknown> {
  session_id: string;
  dest_dir: string;
  total_bytes: number;
  files: { name: string; bytes: number; masked_lines: number }[];
}

export interface CopyCounts {
  referenced: number;
  copied: number;
  missing: number;
  failed: number;
}

export type ImportSessionRequest = Record<string, unknown> & { cwd: string; path: string; copy_id?: string } & (
  | { source: 'metacodes'; report_id?: string }
  | { source: 'claude-code' | 'codex' | 'workbuddy' | 'dsh'; report_id?: never }
);

export interface ImportSessionResult extends Record<string, unknown> {
  session_id: string;
  display_label: string;
  title: string;
  title_guess: string;
  auto_title: string;
  custom_title: string;
  title_source: 'user' | 'auto' | 'guess';
  model: string;
  created_at_ms: number;
  last_modified_ns: number;
  message_count: number;
  byte_size: number;
  archived: boolean;
  format_version: number;
  writer_product: string;
  creator_product: string;
  kernel_version: string;
  tool_results: (CopyCounts & { bytes: number; images?: CopyCounts }) | null;
}

export type ImportProgress = Record<string, unknown> & (
  | { state: 'none' }
  | { state: 'running'; files_done: number; files_total: number | null; bytes_done: number; bytes_total: number | null }
);

export class Runtime {
  constructor(options?: {
    tools?: string[];
    hostTools?: Tool<any>[];
    hostStreamTools?: readonly HostStreamTool<any>[];
    processPlugins?: readonly ProcessPluginSource[];
    enableTeams?: boolean;
    progressUpdates?: boolean;
    library?: string;
    preview?: boolean;
    settings?: RuntimeSettings;
    mcpServers?: readonly McpServer[];
    mcpCatalogLimits?: McpCatalogLimits;
    sessionsDir?: string;
  });
  readonly tools: string[];
  readonly hostTools: Tool<any>[];
  readonly hostStreamTools: readonly HostStreamTool<any>[];
  session(model: string, options?: SessionOptions): Session;
  restoreSession(options: RestoreOptions): Session;
  resolveWorkspaceSkillCatalog(query: SkillCatalogQuery): Promise<{ catalog: SkillCatalog; descriptor: SkillCatalogDescriptor }>;
  releaseSkillCatalog(catalog: SkillCatalog): void;
  setSkillOverrides(request: SkillOverridesRequest): SkillOverridesResult;
  connectConfigured(request: { workspace_root: string; cwd?: string; server?: string }): Record<string, unknown>;
  describeMcp(): McpCatalog;
  refreshMcp(): Promise<bigint>;
  applyMcpConfiguration(configuration: McpConfiguration): Promise<McpApplyReport>;
  listSessions(request: Record<string, unknown>): Record<string, unknown>;
  readMessages(request: Record<string, unknown>): Record<string, unknown>;
  exportSession(request: Record<string, unknown> & { cwd: string; session_id: string; dest_dir: string }): Promise<ExportSessionResult>;
  importSession(request: ImportSessionRequest): Promise<ImportSessionResult>;
  importProgress(request: Record<string, unknown> & { copy_id: string }): ImportProgress;
  resolveSessionId(request: Record<string, unknown>): Record<string, unknown>;
  renameSession(request: Record<string, unknown>): Record<string, unknown>;
  setArchived(request: Record<string, unknown>): Record<string, unknown>;
  migrateSessions(request: Record<string, unknown>): Record<string, unknown>;
  sessionOccupancy(request: Record<string, unknown>): Record<string, unknown>;
  requestHandoff(request: Record<string, unknown>): Record<string, unknown>;
  deleteSession(request: Record<string, unknown>): Record<string, unknown>;
  describeDirectories(): Record<string, unknown>;
  close(): void;
}

export function candidateLibraryPaths(explicit?: string): string[];
