import type { Connection } from "./connection.svelte.ts";
import * as model from "./layout.ts";
import type { Direction, Layout } from "./layout.ts";
import { Pane } from "./pane.svelte.ts";
import { rootId } from "./sidebar/store.svelte.ts";
import { SvelteMap } from "svelte/reactivity";

const STORAGE_KEY = "jig.web.layout";

/** The page's tabs and panes. One pane of the current tab has focus. */
export class Workspace {
  layout = $state<Layout>({ tabs: [], current: 0 });
  readonly panes = new SvelteMap<number, Pane>();
  connection: Connection = null!;

  get tab() {
    return this.layout.tabs[this.layout.current];
  }

  get focused(): Pane | null {
    return this.tab ? this.panes.get(this.tab.focused) ?? null : null;
  }

  /** Shows the layout of the last visit to this browser tab, or one pane on `agent`. */
  start(connection: Connection, agent: string) {
    this.connection = connection;
    if (this.#restore()) {
      if (agent && this.focused) this.focused.show(agent);
      return;
    }
    this.layout = model.single(this.#open(agent).id);
  }

  #open(agent: string) {
    const pane = new Pane(this.connection, agent);
    this.panes.set(pane.id, pane);
    return pane;
  }

  #dispose(ids: number[]) {
    for (const id of ids) {
      this.panes.get(id)?.close();
      this.panes.delete(id);
    }
  }

  /** Opens `agent` in a new pane beside the focused one. */
  split(direction: Direction, agent = this.focused?.agent ?? this.connection.root) {
    const focused = this.focused;
    if (!focused) return;
    model.split(this.layout, focused.id, direction, this.#open(agent).id);
  }

  newTab(agent = this.focused?.agent ?? this.connection.root) {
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
    if (ids.some((id) => typeof saved.agents?.[id] !== "string")) return false;
    const renamed = new Map(ids.map((id) => [id, this.#open(rootId(saved.agents[id] as string)).id]));
    model.renamePanes(layout, (id) => renamed.get(id)!);
    this.layout = layout;
    return true;
  }
}
