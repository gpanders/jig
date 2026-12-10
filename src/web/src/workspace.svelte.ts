import { SvelteMap } from "svelte/reactivity";
import type { Connection, PaneHost } from "./connection.svelte.ts";
import { rootId, sessionOf } from "./ids.ts";
import * as model from "./layout.ts";
import type { Direction, Layout } from "./layout.ts";
import { Pane } from "./pane.svelte.ts";

const STORAGE_KEY = "jig.web.layout";

/** Opens and closes the connections to sessions' cores. */
export interface Link {
  /** Opens a connection to the session `id`, whose panes `host` lists. */
  open(id: string, host: PaneHost): Connection;
  close(connection: Connection): void;
}

/**
 * The page's tabs and panes. One pane of the current tab has focus. Each
 * session that a pane shows has one connection, which closes with the
 * last pane on it.
 */
export class Workspace {
  layout = $state<Layout>({ tabs: [], current: 0 });
  readonly panes = new SvelteMap<number, Pane>();
  /** The connections by session ID. */
  readonly connections = new SvelteMap<string, Connection>();

  constructor(readonly link: Link) {}

  get tab() {
    return this.layout.tabs[this.layout.current];
  }

  get focused(): Pane | null {
    return this.tab ? this.panes.get(this.tab.focused) ?? null : null;
  }

  /** Shows the layout of the last visit to this browser tab, or one pane on `agent`. Returns true if restored. */
  start(agent: string): boolean {
    if (this.#restore()) {
      if (agent && this.focused) this.show(this.focused, agent);
      return true;
    }
    this.layout = model.single(this.#open(agent).id);
    return false;
  }

  /** The connection to the session `id`, which opens if no pane shows the session. */
  connection(id: string): Connection {
    const open = this.connections.get(id);
    if (open) return open;
    const host: PaneHost = {
      panes: () => [...this.panes.values()].filter((pane) => pane.connection === connection),
      focused: () => (this.focused?.connection === connection ? this.focused : undefined),
      focusPane: (pane) => {
        const tabIndex = model.tabOf(this.layout, pane.id);
        if (tabIndex >= 0) {
          this.layout.current = tabIndex;
          this.focus(pane.id);
        }
      },
    };
    const connection = this.link.open(id, host);
    this.connections.set(id, connection);
    return connection;
  }

  /** Shows `agent`, of any session, in `pane`. */
  show(pane: Pane, agent: string) {
    pane.show(agent, this.connection(sessionOf(agent)));
    this.#prune();
  }

  #open(agent: string) {
    const pane = new Pane(this.connection(sessionOf(agent)), agent);
    this.panes.set(pane.id, pane);
    return pane;
  }

  #dispose(ids: number[]) {
    for (const id of ids) {
      this.panes.get(id)?.close();
      this.panes.delete(id);
    }
    this.#prune();
  }

  // Closes the connections that no pane shows.
  #prune() {
    const shown = new Set([...this.panes.values()].map((pane) => pane.connection));
    for (const [id, connection] of this.connections) {
      if (shown.has(connection)) continue;
      this.connections.delete(id);
      this.link.close(connection);
    }
  }

  /** Opens `agent` in a new pane beside `target` (defaulting to the focused pane). */
  split(direction: Direction, agent = this.focused?.agent ?? "", target = this.focused?.id) {
    if (target == null || !this.panes.has(target)) return;
    model.split(this.layout, target, direction, this.#open(agent).id);
  }

  newTab(agent = this.focused?.agent ?? "") {
    model.newTab(this.layout, this.#open(agent).id);
  }

  close(id = this.focused?.id) {
    if (id != null) this.#dispose(model.close(this.layout, id));
  }

  closeTab(index = this.layout.current) {
    this.#dispose(model.closeTab(this.layout, index));
  }

  focus(id: number) {
    model.focus(this.layout, id);
  }

  focusNext(step: number) {
    model.focusNext(this.layout, step);
  }

  nextTab(step: number) {
    model.nextTab(this.layout, step);
  }

  selectTab(index: number) {
    if (this.layout.tabs[index]) this.layout.current = index;
  }

  zoom() {
    model.zoom(this.layout);
  }

  /** The panes of the tab at `index`. */
  panesOf(index = this.layout.current) {
    const tab = this.layout.tabs[index];
    return tab ? model.panesOf(tab.root).map((id) => this.panes.get(id)!) : [];
  }

  /** Keeps the layout for a reload of this browser tab. */
  save() {
    if (this.layout.tabs.length === 0) return;
    const agents = Object.fromEntries([...this.panes].map(([id, pane]) => [id, pane.agent]));
    try {
      sessionStorage.setItem(STORAGE_KEY, JSON.stringify({ layout: $state.snapshot(this.layout), agents }));
    } catch {}
  }

  #restore() {
    let saved: { layout: unknown; agents: Record<string, unknown> };
    try {
      saved = JSON.parse(sessionStorage.getItem(STORAGE_KEY) ?? "null");
    } catch {
      return false;
    }
    if (!saved || !model.isLayout(saved.layout)) return false;
    const layout = saved.layout;
    const ids = model.layoutPanes(layout);
    if (ids.some((id) => typeof saved.agents?.[id] !== "string" || !(saved.agents[id] as string).trim())) return false;
    const renamed = new Map(ids.map((id) => [id, this.#open(rootId(saved.agents[id] as string)).id]));
    model.renamePanes(layout, (id) => renamed.get(id)!);
    this.layout = layout;
    return true;
  }
}
