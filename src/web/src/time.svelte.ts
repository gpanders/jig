/** A duration such as "42s", "3m 05s" or "2h 07m". */
export function formatElapsed(ms: number) {
  const seconds = Math.max(0, Math.floor(ms / 1000));
  if (seconds < 60) return `${seconds}s`;
  const minutes = Math.floor(seconds / 60);
  if (minutes < 60) return `${minutes}m ${String(seconds % 60).padStart(2, "0")}s`;
  const hours = Math.floor(minutes / 60);
  return `${hours}h ${String(minutes % 60).padStart(2, "0")}m`;
}

/** A duration with tenths of a second under a minute, such as "4.2s". */
export function formatElapsedTenths(ms: number) {
  const tenths = Math.floor((Math.max(0, ms) + 50) / 100);
  if (tenths < 600) return `${Math.floor(tenths / 10)}.${tenths % 10}s`;
  return formatElapsed(Math.floor(tenths / 10) * 1000);
}

/** A tool call duration, or empty when it would render as zero. */
export function formatToolElapsed(ms: number, running: boolean) {
  if (running) return ms >= 1000 ? formatElapsed(ms) : "";
  return ms >= 50 ? formatElapsedTenths(ms) : "";
}

/** A ticking clock in milliseconds, which updates once a second while `on` holds. */
export function ticker(on: () => boolean, interval = 1000) {
  let now = $state(Date.now());
  $effect(() => {
    if (!on()) return;
    now = Date.now();
    const timer = setInterval(() => (now = Date.now()), interval);
    return () => clearInterval(timer);
  });
  return { get now() { return now; } };
}
