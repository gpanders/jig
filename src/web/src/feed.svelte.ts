import { SvelteMap } from "svelte/reactivity";
import type { Available, Level, Status } from "./protocol.ts";
import { Transcript } from "./transcript/model.svelte.ts";

/** What one subscribed agent shows: its transcript, queue, status, actions and selection. */
export class Feed {
  readonly transcript: Transcript;
  queued = $state<string[]>([]);
  status = $state<Status | null>(null);
  running = $state(false);
  available = $state(new SvelteMap<string, Available>());
  selection = $state({ model: "", level: null as Level | null });
  /** The agent's title when it left the agent index. */
  endedTitle = $state("");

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
  }

  dispose() {
    this.transcript.dispose();
  }
}
