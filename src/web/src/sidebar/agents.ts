import { agentNumber, rootId } from "../ids.ts";
import type { AgentRun } from "../live.ts";
import type { Agent } from "../protocol.ts";

export const MAX_FINISHED_AGENTS = 5;

export interface AgentRow {
  agent: Agent;
  depth: number;
}

function isSelfActive(agent: Agent, run: AgentRun, viewing: string | null, busyAgents: ReadonlySet<string>): boolean {
  return (
    run.started_ms !== null ||
    run.waiting !== null ||
    run.retry !== null ||
    run.failure !== null ||
    busyAgents.has(rootId(agent.id)) ||
    agent.id === viewing
  );
}

/**
 * Splits the current session's descendant agents into active rows (depth-first,
 * oldest first) and quiescent finished rows (newest first by agent number,
 * keeping nested grandchildren beneath their parent).
 */
export function partitionAgents(
  agents: readonly Agent[],
  currentSession: string,
  viewing: string | null,
  busyAgents: ReadonlySet<string>,
  runOf: (agent: string) => AgentRun,
): { active: AgentRow[]; finished: AgentRow[] } {
  const children = new Map<string, Agent[]>();
  for (const agent of agents) {
    if (!agent.parent) continue;
    const parent = rootId(agent.parent);
    const list = children.get(parent);
    if (list) list.push(agent);
    else children.set(parent, [agent]);
  }

  const activeIds = new Set<string>();
  const markActive = (agent: Agent): boolean => {
    let anyActive = isSelfActive(agent, runOf(agent.id), viewing, busyAgents);
    for (const child of children.get(rootId(agent.id)) ?? []) {
      if (markActive(child)) anyActive = true;
    }
    if (anyActive) activeIds.add(agent.id);
    return anyActive;
  };
  for (const child of children.get(currentSession) ?? []) markActive(child);

  const active: AgentRow[] = [];
  const addActive = (parent: string, depth: number) => {
    for (const agent of children.get(parent) ?? []) {
      if (!activeIds.has(agent.id)) continue;
      active.push({ agent, depth });
      addActive(rootId(agent.id), depth + 1);
    }
  };
  addActive(currentSession, 1);

  const finished: AgentRow[] = [];
  const addFinished = (parent: string, depth: number) => {
    const list = [...(children.get(parent) ?? [])].sort((a, b) => agentNumber(b.id) - agentNumber(a.id));
    for (const agent of list) {
      if (!activeIds.has(agent.id)) finished.push({ agent, depth });
      addFinished(rootId(agent.id), depth + 1);
    }
  };
  addFinished(currentSession, 1);

  return { active, finished };
}

export function visibleFinishedAgents(
  finished: readonly AgentRow[],
  expanded: boolean,
): { shown: readonly AgentRow[]; hidden: number } {
  if (expanded || finished.length <= MAX_FINISHED_AGENTS) {
    return { shown: finished, hidden: 0 };
  }
  return {
    shown: finished.slice(0, MAX_FINISHED_AGENTS),
    hidden: finished.length - MAX_FINISHED_AGENTS,
  };
}
