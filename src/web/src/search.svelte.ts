import { SvelteSet } from "svelte/reactivity";
import type { Requests, Results } from "$protocol";
import { rootId } from "./ids.ts";
import { arrange } from "./matches.ts";
import type { Pane } from "./pane.svelte.ts";
import { app, small } from "./state.svelte.ts";
import { workspace } from "./stream.ts";

export type SearchHit = Results["search"]["hits"][number];
export type SearchKind = NonNullable<Requests["search"]["kinds"]>[number];

const allKinds: SearchKind[] = ["user_message", "reply", "thinking", "tool_call", "tool_result", "post", "compaction"];

export const filters: { label: string; kinds: SearchKind[] }[] = [
  { label: "All", kinds: allKinds },
  { label: "Prompts", kinds: ["user_message"] },
  { label: "Replies", kinds: ["reply", "thinking"] },
  { label: "Tools", kinds: ["tool_call", "tool_result"] },
];

const PAGE = 200;
const DEBOUNCE_MS = 120;
/** The number of older matches left when the next page loads. */
const PAGE_MARGIN = 5;

/** The search of a pane's transcript or of every agent in its session. */
class Search {
  open = $state(false);
  pane = $state.raw<Pane | null>(null);
  query = $state("");
  filter = $state(0);
  /** Whether the search covers every agent. */
  wide = $state(false);
  /** Whether the side pane lists the matches. */
  listed = $state(false);
  byAgent = $state(true);
  /** The matches, latest first. */
  hits = $state.raw<SearchHit[]>([]);
  cursor = $state<string | null>(null);
  /** The index of the selected match, or -1. */
  index = $state(-1);
  /** Whether the transcript shows the selected match. */
  shown = $state(false);
  busy = $state(false);
  error = $state("");
  /** The agents whose matches the list hides. */
  readonly collapsed = new SvelteSet<string>();
  /** What the last request covered. */
  covered = $state<string | null>(null);
  #stale = false;
  #sequence = 0;
  #timer: ReturnType<typeof setTimeout> | undefined;

  readonly groups = $derived(arrange(this.hits, this.wide && this.byAgent));
  readonly current = $derived(this.hits[this.index] as SearchHit | undefined);

  get kinds() {
    return filters[this.filter].kinds;
  }

  /** The agent or the session to search. */
  get scope() {
    return this.wide ? this.pane?.connection.root ?? null : this.pane?.agent ?? null;
  }

  get count() {
    return `${this.hits.length}${this.cursor ? "+" : ""}`;
  }

  /** Opens the search in the focused pane, or switches an open one between its agent and every agent. */
  toggle() {
    const pane = workspace.focused;
    if (!pane || pane.surface != null) return;
    if (this.open && pane === this.pane) return this.setWide(!this.wide);
    if (pane !== this.pane) {
      this.#release();
      this.wide = false;
    }
    this.pane = pane;
    this.open = true;
    this.changed();
  }

  close() {
    this.open = false;
    clearTimeout(this.#timer);
    this.#release();
  }

  /** Drops the matches, and what the pane waits to show. */
  #release() {
    this.#sequence += 1;
    this.#clear();
    this.error = "";
    if (this.pane) this.pane.target = null;
  }

  #clear() {
    this.hits = [];
    this.cursor = null;
    this.index = -1;
    this.shown = false;
    this.busy = false;
    this.collapsed.clear();
  }

  setWide(wide: boolean) {
    this.wide = wide;
    if (wide) this.listed = true;
    this.changed();
  }

  setListed(listed: boolean) {
    this.listed = listed;
    if (!this.query) this.changed();
  }

  /** Searches again after the query or what it covers changed. */
  changed() {
    this.#stale = true;
    this.#sequence += 1;
    clearTimeout(this.#timer);
    this.#timer = setTimeout(() => this.#run(null), DEBOUNCE_MS);
  }

  more() {
    if (this.cursor && !this.busy && !this.#stale) this.#run(this.cursor);
  }

  #run(before: string | null) {
    const { pane } = this;
    if (!pane) return;
    const sequence = ++this.#sequence;
    this.covered = this.scope;
    const text = this.query;
    if (!text && !this.listed) {
      this.#stale = false;
      this.#clear();
      return;
    }
    const wanted = !text && this.filter === 0 ? filters[1].kinds : this.kinds;
    const kinds = wanted.filter((kind) => kind !== "thinking" || app.options.thinking !== "hidden");
    this.busy = true;
    pane.connection.request(
      "search",
      { text, limit: PAGE, kinds, ...(!this.wide && { agent: pane.agent }), ...(before && { before }) },
      (result, error) => {
        if (sequence !== this.#sequence) return true;
        this.busy = false;
        if (error?.code === "busy") {
          if (!before) this.changed();
          return true;
        }
        this.#stale = false;
        this.error = error ? `Search failed: ${error.message ?? error.code}` : "";
        if (error && before) return true;
        const found = result?.hits ?? [];
        this.cursor = result?.cursor ?? null;
        if (before) {
          this.hits = [...this.hits, ...found];
          return true;
        }
        this.hits = found;
        this.index = found.length > 0 ? 0 : -1;
        this.shown = false;
        this.collapsed.clear();
        if (text && !this.wide) this.go(0);
        return true;
      },
    );
  }

  /** Goes to the next match below or above. Skips the agents that the list hides. */
  step(direction: "newer" | "older") {
    if (this.#stale) return;
    const order = this.groups.flatMap(({ agent, at }) =>
      agent !== null && this.collapsed.has(agent) ? at.filter((index) => index === this.index) : at);
    const at = order.indexOf(this.index) + (direction === "newer" ? 1 : -1);
    if (at < PAGE_MARGIN) this.more();
    if (order[at] !== undefined) this.go(order[at]);
  }

  /** Shows the selected match, or the match above it when the transcript already shows it. */
  next() {
    if (this.shown) this.step("older");
    else if (!this.#stale && this.index >= 0) this.go(this.index);
  }

  /** Shows the match `index` in the transcript. */
  go(index: number) {
    const hit = this.hits[index];
    const { pane } = this;
    if (!hit || !pane) return;
    this.index = index;
    this.shown = true;
    if (rootId(hit.agent) !== rootId(pane.agent)) workspace.show(pane, rootId(hit.agent));
    pane.target = hit;
  }

  /** Shows a match picked from the list, which covers the transcript on a small screen. */
  pick(index: number) {
    if (small.current) this.listed = false;
    this.go(index);
  }

  /** The number of later matches with the same text around them in the entry of the selected match. */
  get later() {
    const { current } = this;
    if (!current) return 0;
    return this.hits.slice(0, this.index).filter((hit) =>
      hit.id === current.id && hit.agent === current.agent && hit.kind === current.kind && hit.call_id === current.call_id
      && hit.snippet?.before === current.snippet?.before && hit.snippet?.after === current.snippet?.after).length;
  }
}

export const search = new Search();
