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
  /** Surfaces explicitly closed by the user in this browser tab, keyed by `${session}\0${surfaceId}`. */
  #dismissedSurfaces = new Set<string>();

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
      if (agent && this.focused && this.focused.surface == null) this.show(this.focused, agent);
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
      onSurfaceUpdate: (surface) => {
        this.#handleSurfaceUpdate(connection, surface);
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

  #open(agent: string, surface: string | null = null) {
    const pane = new Pane(this.connection(sessionOf(agent)), agent, surface);
    this.panes.set(pane.id, pane);
    return pane;
  }

  #surfaceKey(sessionId: string, surfaceId: string) {
    return `${sessionId}\0${surfaceId}`;
  }

  #handleSurfaceUpdate(connection: Connection, surface: import("./protocol.ts").Surface) {
    const sid = connection.root;
    if (!sid) return;
    for (const pane of this.panes.values()) {
      if (pane.connection === connection && pane.surface === surface.id) return;
    }
    if (this.#dismissedSurfaces.has(this.#surfaceKey(sid, surface.id))) return;
    const currentPanes = this.panesOf();
    const existingSurface = currentPanes.find((pane) => pane.connection === connection && pane.surface != null);
    if (existingSurface) {
      existingSurface.showSurface(surface.id, connection);
      return;
    }
    const targetAgent = surface.agent ? rootId(surface.agent) : "";
    const anchor =
      (targetAgent ? currentPanes.find((pane) => pane.connection === connection && !pane.surface && pane.agent === targetAgent) : undefined) ??
      currentPanes.find((pane) => pane.connection === connection && !pane.surface) ??
      currentPanes.find((pane) => pane.connection === connection);
    if (!anchor) return;
    const prevFocus = this.tab?.focused;
    const created = this.#open(sid, surface.id);
    model.split(this.layout, anchor.id, "row", created.id);
    if (prevFocus != null && this.panes.has(prevFocus)) this.focus(prevFocus);
  }

  /** Focuses `surfaceId` if open, reuses a current-tab surface pane in place, or opens a split. */
  showSurface(sessionId: string, surfaceId: string) {
    const sid = rootId(sessionId);
    this.#dismissedSurfaces.delete(this.#surfaceKey(sid, surfaceId));
    const connection = this.connection(sid);
    const existing = [...this.panes.values()].find((pane) => pane.connection === connection && pane.surface === surfaceId);
    if (existing) {
      const tabIndex = model.tabOf(this.layout, existing.id);
      if (tabIndex >= 0) {
        this.layout.current = tabIndex;
        this.focus(existing.id);
      }
      return;
    }
    const target =
      (this.focused?.connection === connection && this.focused.surface != null ? this.focused : undefined) ??
      this.panesOf().find((pane) => pane.connection === connection && pane.surface != null);
    if (target) {
      target.showSurface(surfaceId, connection);
      this.focus(target.id);
      return;
    }
    this.openSurface(sid, surfaceId);
  }

  /** Opens `surfaceId` of `sessionId` in a split beside `target` (or focuses an existing pane). */
  openSurface(sessionId: string, surfaceId: string, direction: Direction = "row", target = this.focused?.id) {
    const sid = rootId(sessionId);
    this.#dismissedSurfaces.delete(this.#surfaceKey(sid, surfaceId));
    const connection = this.connection(sid);
    const existing = [...this.panes.values()].find((pane) => pane.connection === connection && pane.surface === surfaceId);
    if (existing) {
      const tabIndex = model.tabOf(this.layout, existing.id);
      if (tabIndex >= 0) {
        this.layout.current = tabIndex;
        this.focus(existing.id);
      }
      return;
    }
    if (target == null || !this.panes.has(target)) return;
    model.split(this.layout, target, direction, this.#open(sid, surfaceId).id);
  }

  /** Opens `surfaceId` of `sessionId` in a new tab. */
  newSurfaceTab(sessionId: string, surfaceId: string) {
    const sid = rootId(sessionId);
    this.#dismissedSurfaces.delete(this.#surfaceKey(sid, surfaceId));
    model.newTab(this.layout, this.#open(sid, surfaceId).id);
  }

  #dispose(ids: number[]) {
    const closedSurfaces: Array<{ connection: Connection; surface: string }> = [];
    for (const id of ids) {
      const pane = this.panes.get(id);
      if (pane?.surface != null) closedSurfaces.push({ connection: pane.connection, surface: pane.surface });
      pane?.close();
      this.panes.delete(id);
    }
    for (const { connection, surface } of closedSurfaces) {
      const stillShown = [...this.panes.values()].some((pane) => pane.connection === connection && pane.surface === surface);
      if (!stillShown && connection.root) {
        this.#dismissedSurfaces.add(this.#surfaceKey(connection.root, surface));
      }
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
    const surfaces = Object.fromEntries(
      [...this.panes].filter(([, pane]) => pane.surface != null).map(([id, pane]) => [id, pane.surface]),
    );
    try {
      sessionStorage.setItem(STORAGE_KEY, JSON.stringify({ layout: $state.snapshot(this.layout), agents, surfaces }));
    } catch {}
  }

  #restore() {
    let saved: { layout: unknown; agents: Record<string, unknown>; surfaces?: Record<string, unknown> };
    try {
      saved = JSON.parse(sessionStorage.getItem(STORAGE_KEY) ?? "null");
    } catch {
      return false;
    }
    if (!saved || !model.isLayout(saved.layout)) return false;
    const layout = saved.layout;
    const ids = model.layoutPanes(layout);
    if (ids.some((id) => typeof saved.agents?.[id] !== "string" || !(saved.agents[id] as string).trim())) return false;
    const renamed = new Map(ids.map((id) => {
      const rawSurface = saved.surfaces?.[id];
      const surface = typeof rawSurface === "string" && rawSurface.trim() ? rawSurface : null;
      return [id, this.#open(rootId(saved.agents[id] as string), surface).id];
    }));
    model.renamePanes(layout, (id) => renamed.get(id)!);
    this.layout = layout;
    return true;
  }
}
