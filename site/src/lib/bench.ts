/** One benchmark's counts at one commit. */
export type Benchmark = {
  name: string;
  family?: string;
  instructions: number;
  allocations: number;
  frees: number;
  bytes: number;
  peak: number;
};

/** A group of benchmarks of one operation. */
export type Family = { name: string; description: string };

/** One whole-program benchmark's results at one commit. */
export type Program = {
  name: string;
  description: string;
  instructions: number;
  wall_ns: number;
  /** Missing in records from before CPU time was measured. */
  cpu_ns?: number;
  rss: number;
};

/** One commit's benchmark results, as `bench --record` prints them. `time` is the commit time in ISO 8601. */
export type Record = {
  commit: string;
  time: string;
  subject: string;
  families?: Family[];
  benchmarks: Benchmark[];
  programs?: Program[];
  /** The size of the `jig` executable, in bytes. */
  size?: number;
  /** The size of the `jig` executable without its debug info, in bytes. */
  size_without_debug?: number;
};

export type Point<T> = Omit<T, "name"> & {
  commit: string;
  time: string;
  subject: string;
};

/** One benchmark's history, oldest first. */
export type Series<T> = { name: string; points: Point<T>[] };

/** Adds `records` to `history`. A record replaces an older record for the same commit. */
export function merge(history: Record[], records: Record[]): Record[] {
  const byCommit = new Map(history.map((r) => [r.commit, r]));
  for (const r of records) byCommit.set(r.commit, r);
  return [...byCommit.values()].sort(
    (a, b) => Date.parse(a.time) - Date.parse(b.time),
  );
}

/** Splits `history` into one series for each item that `items` returns, in order of first appearance. */
export function series<T extends { name: string }>(
  history: Record[],
  items: (record: Record) => T[] | undefined,
): Series<T>[] {
  const byName = new Map<string, Point<T>[]>();
  for (const record of history) {
    const { commit, time, subject } = record;
    for (const { name, ...values } of items(record) ?? []) {
      const points = byName.get(name) ?? [];
      points.push({ ...values, commit, time, subject } as Point<T>);
      byName.set(name, points);
    }
  }
  return [...byName].map(([name, points]) => ({ name, points }));
}

/** A family with the series of its benchmarks. */
export type Group = Family & { series: Series<Benchmark>[] };

/**
 * Groups the benchmark series by family, in the order of the latest record's families. A benchmark with no family in
 * its latest point is placed in a final unnamed group.
 */
export function groups(history: Record[]): Group[] {
  const latest = history.at(-1)?.families ?? [];
  const all = series(history, (r) => r.benchmarks);
  const byFamily = new Map<string, Group>(
    latest.map((f) => [f.name, { ...f, series: [] }]),
  );
  const other: Group = { name: "", description: "", series: [] };
  for (const s of all) {
    const family = s.points.at(-1)?.family;
    (byFamily.get(family ?? "") ?? other).series.push(s);
  }
  return [...byFamily.values(), other].filter((g) => g.series.length > 0);
}

/**
 * A part of the history: the records within `days` days of the latest record, the records with commit times from
 * `from` to `to`, or all records.
 */
export type Range =
  { days: number } | { from: string; to: string } | { all: true };

/** Returns the records of `history` in `range`, oldest first. */
export function within(history: Record[], range: Range): Record[] {
  if ("days" in range) {
    const latest = history.at(-1);
    if (!latest) return [];
    const start = Date.parse(latest.time) - range.days * 86_400_000;
    return history.filter((r) => Date.parse(r.time) >= start);
  }
  if ("from" in range) {
    const start = Date.parse(range.from);
    const end = Date.parse(range.to);
    return history.filter(
      (r) => Date.parse(r.time) >= start && Date.parse(r.time) <= end,
    );
  }
  return history;
}

/** Returns the UTC day of an ISO 8601 time, such as "Dec 25". */
export function day(time: string): string {
  return new Date(time).toLocaleDateString("en-US", {
    month: "short",
    day: "numeric",
    timeZone: "UTC",
  });
}

/** A step in one benchmark's series: `change` is the ratio of the step to the value before it. */
export type Change<T> = { name: string; change: number; point: Point<T> };

/** Returns the ratio of the step into `values[index]` to the value before it. A step from zero counts as 1. */
export function step(values: number[], index: number): number {
  if (index === 0) return 0;
  const before = values[index - 1];
  if (before === 0) return values[index] === 0 ? 0 : 1;
  return (values[index] - before) / before;
}

/** Returns the steps of `all` in `metric` that are at least `threshold` in size, newest first. */
export function marked<T>(
  all: Series<T>[],
  metric: keyof Point<T>,
  threshold: number,
): Change<T>[] {
  const changes: Change<T>[] = [];
  for (const { name, points } of all) {
    const values = points.map((p) => Number(p[metric]));
    for (let i = 1; i < values.length; i++) {
      const change = step(values, i);
      if (Math.abs(change) >= threshold)
        changes.push({ name, change, point: points[i] });
    }
  }
  return changes.sort(
    (a, b) => Date.parse(b.point.time) - Date.parse(a.point.time),
  );
}
