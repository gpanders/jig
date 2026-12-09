import { SvelteMap } from "svelte/reactivity";
import type { Available, Level, QueuedPrompt, UsageReport } from "./protocol.ts";
import { Transcript } from "./transcript/model.svelte.ts";

/** What one subscribed agent shows: its transcript, queue, actions, selection and usage. */
export class Feed {
  readonly transcript: Transcript;
  queued = $state<QueuedPrompt[]>([]);
  running = $state(false);
  available = $state(new SvelteMap<string, Available>());
  selection = $state({ model: "", level: null as Level | null });
  usage = $state<UsageReport | null>(null);

  constructor(readonly agent: string, fetch: (cursor: number, failed: () => void) => void) {
    this.transcript = new Transcript({ running: () => this.running, fetch });
  }

  setRunning(running: boolean) {
    if (!running) this.transcript.endRun();
    this.running = running;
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
