import { SvelteMap } from "svelte/reactivity";
import type { Available, Level, Notifications, UsageReport } from "$protocol";
import { Transcript, type EntryRange } from "./transcript/model.svelte.ts";

/** A message that waits for the agent. */
export type Queued =
  | { method: "user_message"; ref: number; params: Notifications["user_message"] }
  | { method: "post"; ref: number; params: Notifications["post"] };

/** What one subscribed agent shows: its transcript, queue, actions, selection, usage, and vars. */
export class Feed {
  readonly transcript: Transcript;
  queued = $state<Queued[]>([]);
  running = $state(false);
  available = $state(new SvelteMap<string, Available>());
  selection = $state({ model: "", level: null as Level | null });
  usage = $state<UsageReport | null>(null);
  vars = $state<Record<string, unknown> | null>(null);

  constructor(readonly agent: string, fetch: (range: EntryRange, failed: () => void) => void) {
    this.transcript = new Transcript({ running: () => this.running, fetch });
  }

  setRunning(running: boolean) {
    if (!running) this.transcript.endTurn();
    this.running = running;
  }

  clear() {
    this.transcript.clear();
    this.queued = [];
    this.usage = null;
    this.vars = null;
  }

  dispose() {
    this.transcript.dispose();
  }
}
