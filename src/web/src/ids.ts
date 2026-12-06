/** Normalizes a session's root agent ID (`<session>/0`) to its session ID. */
export function rootId(id: string): string {
  return id.endsWith("/0") ? id.slice(0, -2) : id;
}

/** The number of the agent `id` in its session's tree. The root agent is 0. */
export function agentNumber(id: string): number {
  const slash = id.lastIndexOf("/");
  return slash < 0 ? 0 : Number(id.slice(slash + 1));
}

/** Returns the session ID for an agent ID. */
export function sessionOf(id: string): string {
  const key = rootId(id);
  const slash = key.lastIndexOf("/");
  return slash < 0 ? key : key.slice(0, slash);
}
