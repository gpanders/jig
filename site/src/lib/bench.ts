/** One benchmark's counts at one commit. */
export type Benchmark = {
  name: string;
  instructions: number;
  allocations: number;
  frees: number;
  bytes: number;
  peak: number;
};

/** One commit's benchmark results, as `bench --record` prints them. `time` is the commit time in ISO 8601. */
export type Record = {
  commit: string;
  time: string;
  subject: string;
  benchmarks: Benchmark[];
};

export type Point = Omit<Benchmark, "name"> & { commit: string; time: string; subject: string };

/** One benchmark's history, oldest first. */
export type Series = { name: string; points: Point[] };

/** Adds `records` to `history`. A record replaces an older record for the same commit. */
export function merge(history: Record[], records: Record[]): Record[] {
  const byCommit = new Map(history.map((r) => [r.commit, r]));
  for (const r of records) byCommit.set(r.commit, r);
  return [...byCommit.values()].sort((a, b) => Date.parse(a.time) - Date.parse(b.time));
}

/** Splits `history` into one series for each benchmark, in order of first appearance. */
export function series(history: Record[]): Series[] {
  const byName = new Map<string, Point[]>();
  for (const { commit, time, subject, benchmarks } of history) {
    for (const { name, ...counts } of benchmarks) {
      const points = byName.get(name) ?? [];
      points.push({ commit, time, subject, ...counts });
      byName.set(name, points);
    }
  }
  return [...byName].map(([name, points]) => ({ name, points }));
}
