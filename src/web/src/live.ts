import type { Agent, LiveState, LiveStatus, Status } from "./protocol.ts";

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

/** The agent's id, or "main" for the root, then its state and activity unless it is idle. */
export function agentHint(agent: Agent): string {
  const live = liveOf(agent.status);
  const parts = [agent.parent ? agent.id : "main"];
  if (live.state !== "idle") parts.push(liveTitles[live.state]);
  if (live.activity) parts.push(live.activity);
  return parts.join(" · ");
}
