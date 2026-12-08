import type { Agent, LiveState, LiveStatus, Status, StatusState } from "./protocol.ts";

export const liveTitles: Record<LiveState, string> = {
  working: "Working",
  idle: "Idle",
  blocked: "Waiting for you",
  error: "The last run failed",
};

export function blockedLabel(reason: Status["blocked"]): string {
  if (reason === "permission") return "Waiting for permission";
  if (reason === "question") return "Waiting for answer";
  if (reason === "auth") return "Waiting for login";
  return "Waiting for input";
}

export function liveOf(status: Status): LiveStatus {
  const activity = status.activity?.text ?? null;
  if (status.blocked) return { state: "blocked", activity: blockedLabel(status.blocked) };
  if (status.run) return { state: "working", activity };
  if (status.failure) return { state: "error", activity: status.failure };
  return { state: "idle", activity: null };
}

export type AgentState = "waiting" | "running" | "failed" | "jobs" | "idle";

/** "waiting" while a dialog waits for the user, else "running" during a run, else "failed" after a failed run, else "jobs" when idle with running jobs, else "idle". */
export function agentState(status: Status, hasJobs = false): AgentState {
  if (status.blocked) return "waiting";
  if (status.run || status.state === "running") return "running";
  if (status.failure) return "failed";
  return hasJobs ? "jobs" : "idle";
}

/** The words that show `state`: an agent that only waits on its jobs is idle with jobs running, and one with nothing left to do is idle. */
export function stateLabel(state: string): string {
  if (state === "jobs") return "idle with jobs running";
  return state;
}

/** The agent's id, or "main" for the root, then its state and activity. */
export function agentHint(agent: Agent, hasJobs = false): string {
  const live = liveOf(agent.status);
  const parts = [agent.parent ? agent.id : "main", stateLabel(agentState(agent.status, hasJobs))];
  if (live.activity) parts.push(live.activity);
  return parts.join(" · ");
}
