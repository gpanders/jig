import type { LiveStatus, Status } from "./protocol.ts";

export function liveOf(status: Status): LiveStatus {
  const activity = status.activity?.text ?? null;
  if (status.blocked) return { state: "blocked", activity };
  if (status.run) return { state: "working", activity };
  if (status.failure) return { state: "error", activity: status.failure };
  return { state: "idle", activity: null };
}
