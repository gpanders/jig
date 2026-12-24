import type { SessionEntry } from "$proxy";
import { searchSessions, sidebar } from "./store.svelte.ts";

const DELAY_MS = 180;

/** Finds the sessions that match the search field. Create it while a component initializes. */
export class SessionSearch {
  /** The excerpts of the transcripts that match, by session ID. */
  hits = $state<Record<string, string>>({});
  searching = $state(false);
  readonly words = $derived(sidebar.filter.trim().toLowerCase().split(/\s+/).filter(Boolean));
  #seq = 0;

  constructor() {
    $effect(() => {
      const query = sidebar.filter.trim();
      const seq = ++this.#seq;
      if (query.length < 2) {
        this.hits = {};
        this.searching = false;
        return;
      }
      this.searching = true;
      const timer = setTimeout(async () => {
        const hits = await searchSessions(query);
        if (seq !== this.#seq) return;
        this.hits = hits;
        this.searching = false;
      }, DELAY_MS);
      return () => clearTimeout(timer);
    });
  }

  matches(entry: SessionEntry, project: string, label: string): boolean {
    if (this.words.length === 0 || entry.id in this.hits) return true;
    const text = `${label} ${project} ${entry.cwd} ${entry.title} ${entry.preview}`.toLowerCase();
    return this.words.every((word) => text.includes(word));
  }
}
