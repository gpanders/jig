import type { Tool } from "./model.svelte.ts";

export type GroupSegment =
  | { kind: "single"; key: string; tool: Tool }
  | { kind: "group"; key: string; calls: Tool[] };

export function partitionToolGroup(calls: Tool[], isSingle: (tool: Tool) => boolean): GroupSegment[] {
  const segments: GroupSegment[] = [];
  let run: Tool[] = [];

  const flush = () => {
    if (run.length === 0) return;
    if (run.length === 1) {
      segments.push({ kind: "single", key: run[0].call.id, tool: run[0] });
    } else {
      segments.push({ kind: "group", key: run[0].call.id, calls: run });
    }
    run = [];
  };

  for (const tool of calls) {
    if (tool.held === "hidden") continue;
    if (isSingle(tool)) {
      flush();
      segments.push({ kind: "single", key: tool.call.id, tool });
    } else {
      run.push(tool);
    }
  }
  flush();
  return segments;
}
