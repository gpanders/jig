import { agentNumber, rootId } from "../ids.ts";
import type { AgentTurn } from "../live.ts";
import type { Agent } from "$protocol";

export const MAX_FINISHED_AGENTS = 5;

export interface AgentRow {
  agent: Agent;
  depth: number;
}

const EMPTY_SET: ReadonlySet<string> = new Set();

function isSelfActive(
  agent: Agent,
  run: AgentTurn,
  viewing: string | null,
  busyAgents: Pick<ReadonlySet<string>, "has">,
  unread: ReadonlySet<string>,
): boolean {
  const key = rootId(agent.id);
  return (
    run.started_ms !== null ||
    run.waiting !== null ||
    run.retry !== null ||
    run.failure !== null ||
    busyAgents.has(key) ||
    unread.has(key) ||
    agent.id === viewing
  );
}

/**
 * Splits a session's descendant agents into active rows (depth-first,
 * oldest first) and quiescent finished rows (newest first by agent number,
 * keeping nested grandchildren beneath their parent). Hidden agents are in
 * hidden rows, except the viewed one and the agents above it.
 */
export function partitionAgents(
  agents: readonly Agent[],
  currentSession: string,
  viewing: string | null,
  busyAgents: Pick<ReadonlySet<string>, "has">,
  turnOf: (agent: string) => AgentTurn,
  unread: ReadonlySet<string> = EMPTY_SET,
): { active: AgentRow[]; finished: AgentRow[]; hidden: AgentRow[] } {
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
    let anyActive = agent.hidden
      ? agent.id === viewing
      : isSelfActive(agent, turnOf(agent.id), viewing, busyAgents, unread);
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
  const hidden: AgentRow[] = [];
  const addInactive = (parent: string, depth: number) => {
    const list = [...(children.get(parent) ?? [])].sort((a, b) => agentNumber(b.id) - agentNumber(a.id));
    for (const agent of list) {
      if (!activeIds.has(agent.id)) (agent.hidden ? hidden : finished).push({ agent, depth });
      addInactive(rootId(agent.id), depth + 1);
    }
  };
  addInactive(currentSession, 1);

  return { active, finished, hidden };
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

function pickerTier(
  agent: Agent,
  run: AgentTurn,
  viewing: string | null,
  busyAgents: Pick<ReadonlySet<string>, "has">,
  rootSession: string,
): number {
  if (run.waiting !== null) return 0;
  if (run.started_ms !== null) return 1;
  if (busyAgents.has(rootId(agent.id))) return 2;
  if (run.retry !== null || run.failure !== null || agent.id === viewing || rootId(agent.id) === rootSession) return 3;
  return 4;
}

/**
 * Splits a session's agents (including the root agent) for the Switch agent
 * picker into active/root agents ordered by urgency, quiescent finished
 * children ordered newest first, and hidden agents ordered newest first.
 */
export function partitionPickerAgents(
  agents: readonly Agent[],
  currentSession: string,
  viewing: string | null,
  busyAgents: Pick<ReadonlySet<string>, "has">,
  turnOf: (agent: string) => AgentTurn,
): { active: Agent[]; finished: Agent[]; hidden: Agent[] } {
  const root = agents.find((agent) => rootId(agent.id) === currentSession) ?? null;
  const { active: activeRows, finished: finishedRows, hidden: hiddenRows } = partitionAgents(
    agents,
    currentSession,
    viewing,
    busyAgents,
    turnOf,
  );
  const active: Agent[] = [];
  if (root) active.push(root);
  for (const row of activeRows) active.push(row.agent);
  active.sort((a, b) => {
    const tierA = pickerTier(a, turnOf(a.id), viewing, busyAgents, currentSession);
    const tierB = pickerTier(b, turnOf(b.id), viewing, busyAgents, currentSession);
    if (tierA !== tierB) return tierA - tierB;
    const activeA = turnOf(a.id).started_ms ?? 0;
    const activeB = turnOf(b.id).started_ms ?? 0;
    if (activeA !== activeB) return activeB - activeA;
    return agentNumber(a.id) - agentNumber(b.id);
  });
  return {
    active,
    finished: finishedRows.map((row) => row.agent),
    hidden: hiddenRows.map((row) => row.agent),
  };
}
