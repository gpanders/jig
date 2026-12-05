import type { Agent, LiveState, LiveStatus, Status, StatusState } from "./protocol.ts";

export const liveTitles: Record<LiveState, string> = {
  working: "Working",
  idle: "Idle",
  blocked: "Waiting for you",
  error: "The last run failed",
};

export function liveOf(status: Status): LiveStatus {
  const activity = status.activity?.text ?? null;
  if (status.blocked) return { state: "blocked", activity };
  if (status.run) return { state: "working", activity };
  if (status.failure) return { state: "error", activity: status.failure };
  return { state: "idle", activity: null };
}

export type AgentState = "waiting" | "running" | "failed" | StatusState;

/** "waiting" while a dialog waits for the user, else "running" during a run, else "failed" after a failed run, else the status's state. */
export function agentState(status: Status): AgentState {
  if (status.blocked) return "waiting";
  if (status.run) return "running";
  if (status.failure) return "failed";
  return status.state;
}

/** The words that show `state`: an agent that only waits on its jobs or input is idle with jobs running, and one with nothing left to do is idle. */
export function stateLabel(state: string): string {
  if (state === "quiescent") return "idle";
  if (state === "idle") return "idle with jobs running";
  return state;
}

/** The agent's id, or "main" for the root, then its state and activity. */
export function agentHint(agent: Agent): string {
  const live = liveOf(agent.status);
  const parts = [agent.parent ? agent.id : "main", stateLabel(agentState(agent.status))];
  if (live.activity) parts.push(live.activity);
  return parts.join(" · ");
}
