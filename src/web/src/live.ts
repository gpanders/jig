import type { Agent, Retry } from "$protocol";
import type { LiveState, LiveStatus } from "$proxy";

export const liveTitles: Record<LiveState, string> = {
  working: "Working",
  idle: "Idle",
  blocked: "Waiting for you",
  error: "The last run failed",
};

/** An agent's run as its lifecycle messages and open dialogs describe it. */
export interface AgentRun {
  /** When the current run started, or null while the agent is idle. */
  started_ms: number | null;
  activity: { text: string; progress: number | null } | null;
  retry: Retry | null;
  /** The error of the last run when it failed. */
  failure: string | null;
  /** The activity of the agent's oldest open dialog, or null when none is open. */
  waiting: string | null;
}

export const idleRun: AgentRun = { started_ms: null, activity: null, retry: null, failure: null, waiting: null };

export function liveOf(run: AgentRun): LiveStatus {
  if (run.waiting) return { state: "blocked", activity: run.waiting };
  if (run.started_ms != null) return { state: "working", activity: run.activity?.text ?? null };
  if (run.failure) return { state: "error", activity: run.failure };
  return { state: "idle", activity: null };
}

export type AgentStatus = "waiting" | "running" | "failed" | "jobs" | "idle";

/** "waiting" while a dialog waits for the user, else "running" during a run, else "failed" after a failed run, else "jobs" when idle with running jobs, else "idle". */
export function agentState(run: AgentRun, hasJobs = false): AgentStatus {
  if (run.waiting) return "waiting";
  if (run.started_ms != null) return "running";
  if (run.failure) return "failed";
  return hasJobs ? "jobs" : "idle";
}

/** The words that show `state`: an agent that only waits on its jobs is idle with jobs running, and one with nothing left to do is idle. */
export function stateLabel(state: string): string {
  if (state === "jobs") return "idle with jobs running";
  return state;
}

/** The agent's id, or "main" for the root, then its state and activity. */
export function agentHint(agent: Agent, run: AgentRun, hasJobs = false): string {
  const live = liveOf(run);
  const parts = [agent.parent ? agent.id : "main", stateLabel(agentState(run, hasJobs))];
  if (live.activity) parts.push(live.activity);
  return parts.join(" · ");
}
