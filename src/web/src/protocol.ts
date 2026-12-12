// Generated from the Zig protocol types by src/web/protocol_ts.zig.
// Run `mise run web-types` after changing them.

export interface ReplayStart { prepend: boolean }

export interface ReplayEnd { cursor: number | null }

export interface Prompt { text: string; from: string; images: Array<Image>; time: number }

export interface Image { media_type: string; data: string }

export interface QueuedPrompt { id: number; text: string; from: string; images: Array<Image> }

export interface Block { text: string; runs: Array<BlockRun> }

export interface BlockRun { start: number; len: number; style?: Style }

export interface Style { bold?: boolean; italic?: boolean; role?: Role; prefix?: boolean }

export type Role = "normal" | "muted" | "accent" | "added" | "removed" | "warning" | "err" | "hint";

export interface Part { title?: string | null; audience?: Audience; file?: File | null; bundle?: Bundle }

export type Audience = ("model" | "ui")[];

export interface File { path: string; start?: number | null; highlights?: Array<FileHighlight> }

export interface FileHighlight { start: number; end?: number | null; note?: string | null }

export type Bundle = Record<string, unknown>;

export interface Available { name: string; label: string; description: string; source: AvailableSource }

export type AvailableSource = "core" | "extension";

export interface Notice { kind: NoticeKind; content: Bundle; agents: Array<string>; alert: NoticeAlert | null }

export type NoticeKind = "err" | "warning" | "info";

export interface NoticeAlert { title: string | null; body: string }

export interface Compaction { tokens_before: number; tokens_after: number; elapsed_ms: number | null }

export interface Display { parts: Array<Part>; time: number }

export interface Surface { id: string; agent: string; title: string; parts: Array<Part>; data: unknown; actions: Array<string>; version: number; updated_ms: number }

export interface SurfaceRemove { id: string }

export interface Selection { agent: string; model: string; level: Level | null }

export type Level = "off" | "low" | "medium" | "high" | "max";

export interface SessionChoice { name: string; levels: Array<Level>; cost: Cost | null }

export interface Cost { input: number; output: number; cache_read: number; cache_write: number }

export interface UsageReport { model: string; request: Usage; session: Record<string, Usage>; cost: Spent; costs: Record<string, number>; context_tokens: number; context_window: number }

export interface Usage { input: number; output: number; cache_read: number; cache_write: number }

export interface Spent { usd: number; unpriced: number }

export interface Dialog { id: number; agent: string; activity: string; questions: Array<Question> }

export interface Question { header: string; text: Block; options: Array<Option>; multiple: boolean; selected: Array<number> }

export interface Option { label: string; detail: string; hint: string; input: Input | null }

export interface Input { value: string; placeholder: string }

export type AgentSnapshot = Agent & AgentState;

export interface Agent { id: string; parent: string; call: string; name: string; title: string; cwd: string; model: string; level: Level | null }

export interface AgentState { started_ms: number | null; ended: AgentStateEnded | null; activity: Activity | null; retry: Retry | null; calls: number; active_ms: number }

export interface AgentStateEnded { reason: AgentStateEndedReason; time: number; error: string | null }

export type AgentStateEndedReason = "completed" | "interrupted" | "failed" | "paused";

export interface Activity { text: string; progress: number | null }

export interface Retry { attempt: number; max_attempts: number; next_attempt_ms: number | null; reason: string; compaction: boolean }

export interface Job { id: string; agent: string; call: string; tool: string; summary: string; progress: string; display: Block; started_ms: number; status: JobStatus | null; code: number | null; result: Array<Part>; ended_ms: number | null }

export type JobStatus = "completed" | "failed" | "stopped" | "exited" | "signal";

export interface RestartPending { state: RestartPendingState; reason: string }

export type RestartPendingState = "none" | "waiting" | "forcing";

export interface UiAction { name: string }

export interface Subscription { agent: string; stream?: boolean }

export interface ReplayRequest { agent?: string; before?: number | null; limit?: number | null; stream?: boolean }

export interface Reply { id: number; answer: Answer }

export type Answer = { chosen: Array<Array<Choice>> } | { cancel: Record<string, never> };

export interface Choice { index: number; text?: string | null }

export interface ActionReply { id: number; result?: unknown; error?: string | null }

export interface SandboxRun { command: string; args?: Array<string>; cwd?: string; call?: number }

export interface RestartRequest { mode?: RestartRequestMode }

export type RestartRequestMode = "auto" | "force" | "cancel";

export interface StatusRequest { agent?: string | null; details?: boolean; agents?: boolean; jobs?: boolean; dialogs?: boolean; models?: boolean; usage?: boolean; vars?: boolean }

export interface Attached { options: unknown; snapshot: Snapshot }

export interface Snapshot { session: Session; dialogs: Array<Dialog>; agents: Array<AgentSnapshot>; jobs: Array<Job>; surfaces: Array<Surface>; usage: UsageReport | null }

export interface Session { id: string; model: string; level: Level | null; cwd: string; models: Array<SessionChoice>; vars: unknown }

export interface Checked { verdict: CheckedVerdict; path: string; profile: string; reason: string; env: Array<string> }

export type CheckedVerdict = "allow" | "deny";

export interface RestartResult { outcome: RestartResultOutcome; reason: string }

export type RestartResultOutcome = "restarting" | "pending" | "cancelled" | "reloaded";

export interface Status { session: SessionInfo; details: AgentDetails | null; agents: Array<AgentSnapshot> | null; jobs: Array<Job> | null; dialogs: Array<Dialog> | null; models: Array<SessionChoice> | null; usage: UsageReport | null; vars: unknown | null }

export interface SessionInfo { id: string; cwd: string; title: string; preview: string; state: SessionInfoState; activity: string; jobs: number }

export type SessionInfoState = "idle" | "running" | "waiting" | "failed";

export interface AgentDetails { id: string; agent: string; agent_name: string; title: string; cwd: string; journal_path: string; journal_bytes: number | null; socket_path: string; pid: number; model: string; level: Level | null; clients: number; agents: number; active_agents: number; running_jobs: number; total_jobs: number; user_messages: number; assistant_messages: number; tool_calls: number; tool_results: number; compactions: number; cache: CacheInfo | null }

export interface CacheInfo { warming: CacheWarmingInfo }

export interface CacheWarmingInfo { state: CacheWarmingInfoState; interval_s: number | null; next_in_s: number | null; pings: number; cost_usd: number; reason: CacheWarmingInfoReason | null }

export type CacheWarmingInfoState = "idle" | "waiting" | "pinging" | "stopped" | "unavailable";

export type CacheWarmingInfoReason = "break_even" | "max_idle" | "cache_miss" | "failed" | "no_cost" | "no_discount" | "small_prefix" | "threads" | "disabled";

export interface SessionEntry { id: string; cwd: string; vars: unknown; mtime_ms: number; preview: string; title: string; locked: boolean; live: LiveState | null; activity: string | null; older_core: boolean }

export type LiveState = "working" | "idle" | "blocked" | "error";

export interface LiveStatus { state: LiveState; activity: string | null }

export interface Notifications {
  replay_start: ReplayStart;
  replay_end: ReplayEnd;
  resync: null;
  user_message: Prompt;
  queued_prompt: QueuedPrompt;
  reply_start: { time: number };
  text_delta: string;
  thinking_delta: string;
  stream_discard: { text: number; thinking: number; calls: Array<string> };
  reply: { time: number; thinking: string; text: string };
  tool_call: { id: string; parent: string | null; name: string; summary: Block; body: Array<Part>; streaming: boolean };
  tool_start: { call_id: string; started_ms: number; actions: Array<Available> };
  tool_output: { call_id: string; text: string };
  tool_progress: { call_id: string; text: string; display: Block };
  tool_result: { call_id: string; is_error: boolean; summary: Block; body: Array<Part>; time: number; elapsed_ms: number | null };
  notice: Notice;
  compaction: Compaction;
  event: { source: string; text: string; body: Array<Part> };
  display: Display;
  surface_update: Surface;
  surface_remove: SurfaceRemove;
  session: { id: string; cwd: string };
  selection: Selection;
  models: Array<SessionChoice>;
  usage: UsageReport;
  actions: Array<Available>;
  dialog_open: Dialog;
  dialog_close: number;
  agent_start: AgentSnapshot;
  agent_update: AgentSnapshot;
  job_start: Job;
  job_end: { id: string; status: JobStatus; code: number | null; result: Array<Part>; ended_ms: number };
  job_remove: string;
  vars: unknown;
  prompt_start: { id: number; time: number };
  prompts_returned: { count: number; text: string; images: Array<Image> };
  ui_options: unknown;
  restart_pending: RestartPending;
  restarting: null;
  run_action: { id: number; name: string; args: unknown };
  action_cancel: number;
}

export interface Requests {
  attach: { version?: number; name?: string; options?: unknown; actions?: Array<UiAction>; accept?: Array<string>; option_maps?: Array<string> };
  detach: null;
  subscribe: Subscription;
  unsubscribe: string;
  replay: ReplayRequest;
  send_prompt: { agent: string; text: string; images?: Array<Image>; interrupt?: boolean };
  send_event: { agents: Array<string>; source: string; text: string; interrupt?: boolean; run_if_idle?: boolean; visible?: boolean };
  interrupt: string;
  set_model: { agent: string; model: string };
  set_thinking: { agent: string; level: Level };
  set_title: { agent: string; title: string };
  run_action: { agent: string; name: string; call_id?: string; surface?: string; args?: unknown };
  stop_job: { id: string };
  dialog_reply: Reply;
  action_reply: ActionReply;
  change_dir: { agent: string; path: string };
  sandbox_run: SandboxRun;
  restart: RestartRequest;
  status: StatusRequest;
  stop: null;
}

export interface Results {
  attach: Attached;
  detach: null;
  subscribe: null;
  unsubscribe: null;
  replay: null;
  send_prompt: null;
  send_event: null;
  interrupt: null;
  set_model: null;
  set_thinking: null;
  set_title: null;
  run_action: unknown;
  stop_job: null;
  dialog_reply: null;
  action_reply: null;
  change_dir: null;
  sandbox_run: Checked;
  restart: RestartResult;
  status: Status;
  stop: null;
}
