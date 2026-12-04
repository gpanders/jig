import { SvelteMap } from "svelte/reactivity";
import type { Available, Level, Status, UsageReport } from "./protocol.ts";
import { Transcript } from "./transcript/model.svelte.ts";

/** What one subscribed agent shows: its transcript, queue, status, actions, selection and usage. */
export class Feed {
  readonly transcript: Transcript;
  queued = $state<string[]>([]);
  status = $state<Status | null>(null);
  running = $state(false);
  available = $state(new SvelteMap<string, Available>());
  selection = $state({ model: "", level: null as Level | null });
  usage = $state<UsageReport | null>(null);
  /** The agent's title when it left the agent index. */
  endedTitle = $state("");
  /** Whether the core ended the subscription when the agent ended. */
  ended = false;

  constructor(readonly agent: string, fetch: (cursor: number, failed: () => void) => void) {
    this.transcript = new Transcript({ running: () => this.running, fetch });
  }

  setStatus(status: Status) {
    if (!status.run) this.transcript.endRun();
    this.status = status;
    this.running = Boolean(status.run);
  }

  clear() {
    this.transcript.clear();
    this.queued = [];
    this.usage = null;
  }

  dispose() {
    this.transcript.dispose();
  }
}
