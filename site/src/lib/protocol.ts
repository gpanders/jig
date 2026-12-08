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
 * response belongs to.
 */
export type Step = Entry & { index: number; kind: Kind; method: string; request?: number };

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
    text: "The user sends the prompt ping. The model replies pong without tool calls, so the run ends after one turn.",
  },
  {
    name: "tools",
    title: "Tool call",
    text: "The user asks for a shell command. The model calls the bash tool, the tool's output streams to the UI, and a second turn sends the result back to the model.",
  },
  {
    name: "interrupt",
    title: "Interrupt",
    text: "While a slow tool runs, the user sends a second prompt, which waits in the queue, and then interrupts. The run ends, and the queued prompt goes back to the user's editor.",
  },
];

/** Messages that repeat state the UI already shows, hidden unless asked for. */
export const repeated = new Set(["actions", "agent_update"]);

/** Gives each line of a trace its role and pairs each response with its request. */
export function steps(entries: Entry[]): Step[] {
  const requests = new Map<number, number>();
  return entries.map((entry, index) => {
    const { line } = entry;
    if (entry.from === "ui") {
      requests.set(line.id ?? -1, index);
      return { ...entry, index, kind: "request", method: line.method ?? "" };
    }

    if (line.method !== undefined) return { ...entry, index, kind: "message", method: line.method };
    const request = requests.get(line.id ?? -1);
    const method = request === undefined ? "" : (entries[request].line.method ?? "");
    return { ...entry, index, kind: line.error ? "error" : "response", method, request };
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
