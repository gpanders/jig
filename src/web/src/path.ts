/** Replaces a leading `/Users/<name>` or `/home/<name>` segment with `~`. */
export function shortPath(path: string): string {
  return path.replace(/^\/(?:Users|home)\/[^/]+(?=\/|$)/, "~");
}

function trimTrailingSlashes(path: string): string {
  return path.length > 1 ? path.replace(/\/+$/, "") || "/" : path;
}

function abbreviateSegment(segment: string): string {
  if (!segment || segment === "~") return segment;
  if (segment.startsWith(".")) {
    const rest = Array.from(segment.slice(1));
    return rest.length > 0 ? `.${rest[0]}` : segment;
  }
  return Array.from(segment)[0] ?? segment;
}

/** Collapses parent directory names to initials while keeping the basename intact. */
export function abbreviatePath(path: string): string {
  const clean = trimTrailingSlashes(shortPath(path));
  const parts = clean.split("/");
  if (parts.length <= 2) return clean;
  const parents = parts.slice(0, -1).map(abbreviateSegment);
  return `${parents.join("/")}/${parts[parts.length - 1]}`;
}

/** Returns the final path component, or `~` / `/` for home and root. */
export function pathBasename(path: string): string {
  const clean = trimTrailingSlashes(shortPath(path));
  if (clean === "/" || clean === "~") return clean;
  const slash = clean.lastIndexOf("/");
  return slash >= 0 ? clean.slice(slash + 1) : clean;
}

/** Picks the longest form of `path` (`full`, abbreviated parents, or basename) that fits in `maxWidth`. */
export function fitPath(path: string, maxWidth: number, measure: (text: string) => number): string {
  const full = shortPath(path);
  if (!full || maxWidth <= 0) return full;
  const candidates = [full, abbreviatePath(full), pathBasename(full)];
  for (let i = 0; i < candidates.length; i++) {
    const candidate = candidates[i];
    if (i > 0 && candidate === candidates[i - 1]) continue;
    if (measure(candidate) <= maxWidth) return candidate;
  }
  return candidates[candidates.length - 1];
}
