export type Facts = {
  imports: {
    layers: { name: string; may_import: string[] }[];
    exceptions: { from: string; to: string }[];
    links: { from: string; to: string; imports: number }[];
  };
  files: File[];
};

/** A source file. `tests` counts the lines in its test declarations. */
export type File = { path: string; lines: number; tests: number };

export type Module = {
  name: string;
  row: number;
  column: number;
  lines: number;
  tests: number;
  files: File[];
  mayImport: string[];
};

export type EdgeKind = "used" | "unused" | "exception";

export type Edge = { from: string; to: string; imports: number; kind: EdgeKind };

export type ModuleMap = { modules: Module[]; edges: Edge[]; rows: number };

const moduleOf = (path: string) => path.split("/")[0];

/** Places each module one row above the highest module it may import and classifies the edges between modules. */
export function moduleMap(facts: Facts): ModuleMap {
  const layers = facts.imports.layers;
  const allowed = new Map(layers.map((l) => [l.name, new Set(l.may_import.map(moduleOf))]));

  const rows = new Map<string, number>();
  const rowOf = (name: string): number => {
    const known = rows.get(name);
    if (known !== undefined) return known;
    const below = [...(allowed.get(name) ?? [])].filter((dep) => dep !== name).map(rowOf);
    const row = below.length === 0 ? 0 : Math.max(...below) + 1;
    rows.set(name, row);
    return row;
  };

  const columns = new Map<number, number>();
  const modules = layers.map((layer): Module => {
    const row = rowOf(layer.name);
    const column = columns.get(row) ?? 0;
    columns.set(row, column + 1);
    const files = facts.files
      .filter((f) => f.path.includes("/") && moduleOf(f.path) === layer.name)
      .sort((a, b) => b.lines - a.lines || a.path.localeCompare(b.path));
    return {
      name: layer.name,
      row,
      column,
      lines: files.reduce((sum, f) => sum + f.lines, 0),
      tests: files.reduce((sum, f) => sum + f.tests, 0),
      files,
      mayImport: layer.may_import,
    };
  });

  const edges: Edge[] = facts.imports.links.map((link) => ({
    ...link,
    kind: allowed.get(link.from)?.has(link.to) ? "used" : "exception",
  }));
  for (const [from, targets] of allowed) {
    for (const to of targets) {
      if (!edges.some((e) => e.from === from && e.to === to)) edges.push({ from, to, imports: 0, kind: "unused" });
    }
  }

  return { modules, edges, rows: Math.max(0, ...rows.values()) + 1 };
}
