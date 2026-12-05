/** Normalizes a session's root agent ID (`<session>/0`) to its session ID. */
export function rootId(id: string): string {
  return id.endsWith("/0") ? id.slice(0, -2) : id;
}

/** Returns the session ID for an agent ID. */
export function sessionOf(id: string): string {
  const key = rootId(id);
  const slash = key.lastIndexOf("/");
  return slash < 0 ? key : key.slice(0, slash);
}
