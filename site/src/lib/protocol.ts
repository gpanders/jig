/** A variant of the protocol's requests, results, errors or messages, as read from its source. */
export type Variant = { name: string; doc: string; type: string };

export type Protocol = { requests: Variant[]; results: Variant[]; errors: Variant[]; messages: Variant[] };

/** One JSON line on the connection. */
export type Wire = {
  id?: number;
  method?: string;
  agent?: string;
  params?: unknown;
  result?: unknown;
  error?: { code: string; message: string };
};

export type Entry = { from: "ui" | "core"; line: Wire };

export type Kind = "request" | "response" | "error" | "message";

/**
 * A line of a trace and its role. `method` is the request's method for a
 * response or an error. `request` is the index of the request that a
 * response belongs to. `repeats` is true for a message that repeats state
 * the UI already shows: `actions`, and an `agent_updated` that neither starts
 * nor ends a turn.
 */
export type Step = Entry & { index: number; kind: Kind; method: string; request?: number; repeats: boolean };

export type Scenario = { name: string; title: string; text: string };

/** The recorded scenarios, in the order in which they are shown. */
export const scenarios: Scenario[] = [
  {
    name: "connect",
    title: "Connect",
    text: "A UI attaches to the session, subscribes to the agent and asks for the agent's past transcript. The agent has no history yet, so the replay is empty.",
  },
  {
    name: "prompt",
    title: "Prompt",
    text: "The user sends the prompt ping. The model replies pong without tool calls, so the turn ends after one step.",
  },
  {
    name: "tools",
    title: "Tool call",
    text: "The user asks for a shell command. The model calls the bash tool, the tool's output streams to the UI, and a second step sends the result back to the model.",
  },
  {
    name: "queue",
    title: "Queued prompt",
    text: "While a tool runs, the user sends a second prompt. It waits in the queue until the turn ends, and then starts a new turn.",
  },
  {
    name: "interrupt",
    title: "Interrupt",
    text: "While a slow tool runs, the user sends a second prompt, which waits in the queue, and then interrupts. The turn ends, and the queued prompt goes back to the user's editor.",
  },
  {
    name: "agent",
    title: "Child agent",
    text: "The model starts a child agent as a background job. The UI subscribes to the child to see its turn, and stops the child's job.",
  },
  {
    name: "reconnect",
    title: "Reconnect",
    text: "A UI attaches to a session that already has history. The replay sends the past transcript between replay_started and replay_ended.",
  },
  {
    name: "errors",
    title: "Errors",
    text: "The core rejects requests with an error code: an action from a UI that is not attached, and requests for an unknown agent, job, or action.",
  },
];

/** Gives each line of a trace its role and pairs each response with its request. */
export function steps(entries: Entry[]): Step[] {
  const requests = new Map<number, number>();
  const running = new Map<string, boolean>();
  return entries.map((entry, index) => {
    const { line } = entry;
    if (entry.from === "ui") {
      requests.set(line.id ?? -1, index);
      return { ...entry, index, kind: "request", method: line.method ?? "", repeats: false };
    }

    if (line.method !== undefined) {
      let repeats = line.method === "actions";
      if (line.method === "agent_started" || line.method === "agent_updated") {
        const { agent, state } = line.params as { agent: { id: string }; state: { started_ms: number | null } };
        const { id } = agent;
        const now = state.started_ms != null;
        repeats = line.method === "agent_updated" && running.get(id) === now;
        running.set(id, now);
      }
      return { ...entry, index, kind: "message", method: line.method, repeats };
    }
    const request = requests.get(line.id ?? -1);
    const method = request === undefined ? "" : (entries[request].line.method ?? "");
    return { ...entry, index, kind: line.error ? "error" : "response", method, request, repeats: false };
  });
}

/** The connections that receive a step. */
export function recipient(step: Step): string {
  switch (step.kind) {
    case "request":
      return "The core. It sends exactly one response with the same id.";
    case "response":
    case "error":
      return `Only the connection that sent request ${step.line.id}.`;
    case "message":
      return step.line.agent
        ? "Every connection that subscribed to this agent."
        : "Every connection that subscribed to an agent. The message concerns the whole session, not one agent.";
  }
}
