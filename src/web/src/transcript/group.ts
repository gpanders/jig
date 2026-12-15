import type { Options } from "../state.svelte.ts";
import type { Tool } from "./model.svelte.ts";

export type GroupSegment =
  | { kind: "single"; tool: Tool }
  | { kind: "group"; calls: Tool[] };

export function toolLabel(mode: Options["tool_presentation"], name: string, icon: boolean): string {
  if (mode === "neither") return "";
  if (mode !== "compact" || !icon) return name;
  const dot = name.indexOf(".");
  return dot === -1 ? "" : name.slice(dot + 1);
}

const threshold = 5;
const tail = 2;

export function partitionToolGroup(
  calls: Tool[],
  active: boolean,
  isFailed: (tool: Tool) => boolean = (tool) => tool.state === "failed",
): GroupSegment[] {
  const segments: GroupSegment[] = [];
  let run: Tool[] = [];

  const flush = () => {
    if (run.length === 0) return;
    if (run.length === 1) {
      segments.push({ kind: "single", tool: run[0] });
    } else {
      segments.push({ kind: "group", calls: run });
    }
    run = [];
  };

  const completed = (tool: Tool) => tool.state === "done" || tool.state === "failed";
  let remaining = 0;
  if (active) for (const tool of calls) if (completed(tool)) remaining++;
  const keep = remaining < threshold ? remaining : tail;
  for (const tool of calls) {
    const recent = active && remaining <= keep;
    const done = completed(tool);
    if (active && done) remaining--;
    if (!done || recent || (active && isFailed(tool)) || (tool.open && !tool.groupOpen)) {
      flush();
      segments.push({ kind: "single", tool });
    } else {
      run.push(tool);
    }
  }
  flush();
  return segments;
}
