import type { Agent, Retry } from "$protocol";
import type { LiveState, LiveStatus } from "$proxy";
import { formatElapsed } from "./time.svelte.ts";

export const liveTitles: Record<LiveState, string> = {
  working: "Working",
  idle: "Idle",
  blocked: "Waiting for you",
  error: "The last turn failed",
};

/** Unified session/tab indicator state, mirroring the TUI's program status. */
export type ProgramState = "blocked" | "working" | "error" | "done" | "jobs" | "idle";

export interface ProgramStatus {
  state: ProgramState;
  activity: string | null;
}

export const programTitles: Record<ProgramState, string> = {
  blocked: "Waiting for you",
  working: "Working",
  error: "The last turn failed",
  done: "Unread reply",
  jobs: "Idle with jobs running",
  idle: "Idle",
};

export const PROGRAM_PRIORITY: Record<ProgramState, number> = {
  blocked: 5,
  working: 4,
  error: 3,
  done: 2,
  jobs: 1,
  idle: 0,
};

export function jobsRunning(count: number): string {
  return `${count} ${count === 1 ? "job" : "jobs"} running`;
}

export function programStatusOf(live: LiveStatus | null, unread: boolean): ProgramStatus {
  if (live?.state === "blocked") return { state: "blocked", activity: live.activity };
  if (live?.state === "working") return { state: "working", activity: live.activity };
  if (live?.state === "error") return { state: "error", activity: live.activity };
  const jobs = live != null && live.jobs > 0 ? jobsRunning(live.jobs) : null;
  if (unread) return { state: "done", activity: jobs };
  if (jobs) return { state: "jobs", activity: jobs };
  return { state: "idle", activity: null };
}

export function highestProgramState(states: Iterable<ProgramState>): ProgramState {
  let best: ProgramState = "idle";
  let bestScore = 0;
  for (const state of states) {
    const score = PROGRAM_PRIORITY[state];
    if (score > bestScore) {
      best = state;
      bestScore = score;
    }
  }
  return best;
}

/** An agent's run as its lifecycle messages and open dialogs describe it. */
export interface AgentTurn {
  /** When the current turn started, or null while the agent is idle. */
  started_ms: number | null;
  activity: { text: string; progress: number | null } | null;
  retry: Retry | null;
  /** The error of the last turn when it failed. */
  failure: string | null;
  /** The activity of the agent's oldest open dialog, or null when none is open. */
  waiting: string | null;
}

export const idleTurn: AgentTurn = { started_ms: null, activity: null, retry: null, failure: null, waiting: null };

export function liveOf(run: AgentTurn, jobs = 0): LiveStatus {
  if (run.waiting) return { state: "blocked", activity: run.waiting, jobs };
  if (run.started_ms != null) return { state: "working", activity: run.activity?.text ?? null, jobs };
  if (run.failure) return { state: "error", activity: run.failure, jobs };
  return { state: "idle", activity: null, jobs };
}

export type AgentStatus = "waiting" | "running" | "failed" | "jobs" | "idle";

/** "waiting" while a dialog waits for the user, else "running" during a turn, else "failed" after a failed turn, else "jobs" when idle with running jobs, else "idle". */
export function agentState(run: AgentTurn, hasJobs = false): AgentStatus {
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
export function agentHint(agent: Agent, run: AgentTurn, hasJobs = false): string {
  const live = liveOf(run);
  const parts = [agent.parent ? agent.id : "main", stateLabel(agentState(run, hasJobs))];
  if (live.activity) parts.push(live.activity);
  return parts.join(" · ");
}

/** The footer status line for one pane, including elapsed time while a turn is active. */
export function statusLine(
  connectionLine: { text: string; kind: string } | null,
  run: AgentTurn,
  running: boolean,
  now: number,
): { text: string; kind: string } {
  if (connectionLine) return connectionLine;
  const elapsed = run.started_ms != null ? formatElapsed(now - run.started_ms) : null;
  if (run.waiting) {
    return { text: elapsed ? `${run.waiting} · ${elapsed}` : run.waiting, kind: "blocked" };
  }
  if (run.activity) {
    const { text, progress } = run.activity;
    const label = progress == null ? text : `${text} ${progress}%`;
    return { text: elapsed ? `${label} · ${elapsed}` : label, kind: "working" };
  }
  if (running) {
    return { text: elapsed ? `Working · ${elapsed}` : "Working", kind: "working" };
  }
  return { text: "Ready", kind: "" };
}
