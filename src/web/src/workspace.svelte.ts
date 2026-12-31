import { SvelteMap } from "svelte/reactivity";
import type { Connection, PaneHost } from "./connection.svelte.ts";
import { rootId, sessionOf } from "./ids.ts";
import * as model from "./layout.ts";
import type { Direction, Layout, Source, Target } from "./layout.ts";
import { isValidByteRange, type EditorMarker } from "./footer/paste.ts";
import type { ReferenceAnnotation } from "./footer/completion.ts";
import { Pane, type SavedDraft } from "./pane.svelte.ts";

const STORAGE_KEY = "jig.web.layout";

function parseMarkers(raw: unknown, prompt: string): EditorMarker[] {
  if (!Array.isArray(raw) || prompt.length === 0) return [];
  return raw.filter((item): item is EditorMarker => {
    if (!item || typeof item !== "object") return false;
    const m = item as Record<string, unknown>;
    if (!m.range || typeof m.range !== "object") return false;
    const r = m.range as Record<string, unknown>;
    if (typeof r.start !== "number" || typeof r.end !== "number" || !isValidByteRange(prompt, { start: r.start, end: r.end })) {
      return false;
    }
    if (m.kind === "paste") return typeof m.content === "string";
    if (m.kind === "image") return Boolean(m.image && typeof m.image === "object");
    return false;
  });
}

function parseAnnotations(raw: unknown, prompt: string): ReferenceAnnotation[] {
  if (!Array.isArray(raw) || prompt.length === 0) return [];
  return raw
    .filter(
      (item) =>
        item &&
        typeof item === "object" &&
        typeof item.provider === "string" &&
        typeof item.value === "string" &&
        item.range &&
        typeof item.range.start === "number" &&
        typeof item.range.end === "number" &&
        isValidByteRange(prompt, item.range),
    )
    .map((item) => ({
      range: { start: item.range.start, end: item.range.end },
      provider: item.provider,
      value: item.value,
      available: item.available !== false,
    }));
}

/** Opens and closes the connections to sessions' cores. */
export interface Link {
  /** Opens a connection to the session `id`, whose panes `host` lists. */
  open(id: string, host: PaneHost): Connection;
  close(connection: Connection): void;
  onRunStarted?(agent: string): void;
  onRunCompleted?(agent: string): void;
  onAgentRemoved?(agent: string): void;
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
  readonly #drafts = new Map<string, SavedDraft>();

  /** `kept` holds the layout after the window closes, for an installed app. */
  constructor(readonly link: Link, readonly kept: Pick<Storage, "getItem" | "setItem"> | null = null) {}

  get tab() {
    return this.layout.tabs[this.layout.current];
  }

  get focused(): Pane | null {
    return this.tab ? this.panes.get(this.tab.focused) ?? null : null;
  }

  /**
   * Shows the layout of the last visit to this browser tab, else the layout in `kept`,
   * else one pane on `agent`. Returns true if restored.
   */
  start(agent: string): boolean {
    if (this.#restore(sessionStorage)) {
      if (agent && this.focused && this.focused.surface == null) this.show(this.focused, agent);
      return true;
    }
    if (this.kept && this.#restore(this.kept)) return true;
    this.layout = model.single(this.#open(agent).id);
    return false;
  }

  /** The connection to the session `id`, which opens if no pane shows the session. */
  connection(id: string): Connection {
    const open = this.connections.get(id);
    if (open) return open;
    let connection: Connection | undefined;
    const host: PaneHost = {
      panes: () => (connection ? [...this.panes.values()].filter((pane) => pane.connection === connection) : []),
      focused: () => (connection && this.focused?.connection === connection ? this.focused : undefined),
      focusPane: (pane) => {
        const tabIndex = model.tabOf(this.layout, pane.id);
        if (tabIndex >= 0) {
          this.layout.current = tabIndex;
          this.focus(pane.id);
        }
      },
      onSurfaceUpdate: (surface) => {
        if (connection) this.#handleSurfaceUpdate(connection, surface);
      },
      onSurfaceRemove: (id) => {
        if (connection) this.#handleSurfaceRemove(connection, id);
      },
      onRunStarted: (agent) => {
        if (agent) this.link.onRunStarted?.(agent);
      },
      onRunCompleted: (agent) => {
        if (agent) this.link.onRunCompleted?.(agent);
      },
      onAgentRemoved: (agent) => {
        if (agent) this.link.onAgentRemoved?.(agent);
      },
    };
    connection = this.link.open(id, host);
    this.connections.set(id, connection);
    return connection;
  }

  /** Shows `agent`, of any session, in `pane`. */
  show(pane: Pane, agent: string) {
    pane.show(agent, this.connection(sessionOf(agent)));
    this.#prune();
  }

  #open(agent: string, surface: string | null = null, loadDraft = true) {
    const pane = new Pane(this.connection(sessionOf(agent)), agent, surface, this.#drafts, loadDraft);
    this.panes.set(pane.id, pane);
    return pane;
  }

  #handleSurfaceUpdate(connection: Connection, surface: import("$protocol").Surface) {
    const sid = connection.root;
    if (!sid || !surface.open) return;
    for (const pane of this.panes.values()) {
      if (pane.connection === connection && pane.surface === surface.id) return;
    }
    const currentPanes = this.panesOf();
    const existingSurface = currentPanes.find((pane) => pane.connection === connection && pane.surface != null);
    if (existingSurface) {
      existingSurface.showSurface(surface.id, connection);
      return;
    }
    const targetAgent = rootId(surface.agent);
    const anchor =
      currentPanes.find((pane) => pane.connection === connection && !pane.surface && pane.agent === targetAgent) ??
      currentPanes.find((pane) => pane.connection === connection && !pane.surface) ??
      currentPanes.find((pane) => pane.connection === connection);
    if (!anchor) return;
    const prevFocus = this.tab?.focused;
    const created = this.#open(sid, surface.id);
    model.split(this.layout, anchor.id, "row", created.id);
    if (prevFocus != null && this.panes.has(prevFocus)) this.focus(prevFocus);
  }

  #handleSurfaceRemove(connection: Connection, surfaceId: string) {
    const matching = [...this.panes.values()].filter(
      (pane) => pane.connection === connection && pane.surface === surfaceId,
    );
    for (const pane of matching) {
      if (this.panes.size === 1) {
        pane.show(connection.root, connection);
      } else {
        this.close(pane.id);
      }
    }
  }

  /** Focuses `surfaceId` if open, reuses a current-tab surface pane in place, or opens a split. */
  showSurface(sessionId: string, surfaceId: string) {
    const sid = rootId(sessionId);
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
    model.newTab(this.layout, this.#open(sid, surfaceId).id);
  }

  #dispose(ids: number[]) {
    for (const id of ids) {
      const pane = this.panes.get(id);
      pane?.close();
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

  moveTab(from: number, to: number): boolean {
    return model.moveTab(this.layout, from, to);
  }

  /** Moves a pane or a tab, and returns false if it cannot go to `target`. */
  move(source: Source, target: Target): boolean {
    return model.move(this.layout, source, target);
  }

  /** The pane that shows `surfaceId` of `sessionId`. */
  surfacePane(sessionId: string, surfaceId: string): Pane | undefined {
    const connection = this.connections.get(rootId(sessionId));
    return [...this.panes.values()].find((pane) => pane.connection === connection && pane.surface === surfaceId);
  }

  /** Moves `surfaceId` of `sessionId` like `move`, in a new pane if none shows it. */
  moveSurface(sessionId: string, surfaceId: string, target: Target): boolean {
    const pane = this.surfacePane(sessionId, surfaceId) ?? this.#open(rootId(sessionId), surfaceId);
    if (this.move({ pane: pane.id }, target)) return true;
    if (model.tabOf(this.layout, pane.id) < 0) this.#dispose([pane.id]);
    return false;
  }

  zoom() {
    model.zoom(this.layout);
  }

  /** Agent IDs shown as transcripts in the currently active tab. */
  visibleAgents(): Set<string> {
    const ids = new Set<string>();
    for (const pane of this.panesOf()) {
      if (pane.surface != null) continue;
      const agent = rootId(pane.agent);
      if (agent) ids.add(agent);
    }
    return ids;
  }

  /** Whether any transcript pane in any tab currently shows `agent`. */
  hasOpenAgent(agent: string): boolean {
    const target = rootId(agent);
    if (!target) return false;
    for (const pane of this.panes.values()) {
      if (pane.surface == null && rootId(pane.agent) === target) return true;
    }
    return false;
  }

  /** Session IDs shown as transcripts in the currently active tab. */
  visibleSessions(): Set<string> {
    const ids = new Set<string>();
    for (const pane of this.panesOf()) {
      if (pane.surface != null) continue;
      const sid = sessionOf(pane.agent);
      if (sid) ids.add(sid);
    }
    return ids;
  }

  /** Focuses an existing transcript pane showing exact agent `agent`, returning true if found. */
  focusAgent(agent: string): boolean {
    const target = rootId(agent);
    if (!target) return false;
    const currentPanes = this.panesOf();
    const match =
      currentPanes.find((pane) => pane.surface == null && rootId(pane.agent) === target)
      ?? [...this.panes.values()].find((pane) => pane.surface == null && rootId(pane.agent) === target);
    if (!match) return false;
    const tabIndex = model.tabOf(this.layout, match.id);
    if (tabIndex < 0) return false;
    this.layout.current = tabIndex;
    this.focus(match.id);
    return true;
  }

  /** Focuses an existing transcript pane showing session `id`, returning true if found. */
  focusSession(id: string): boolean {
    const sid = rootId(id);
    if (!sid) return false;
    if (this.focusAgent(sid)) return true;
    const currentPanes = this.panesOf();
    const match =
      currentPanes.find((pane) => pane.surface == null && sessionOf(pane.agent) === sid)
      ?? [...this.panes.values()].find((pane) => pane.surface == null && sessionOf(pane.agent) === sid);
    if (!match) return false;
    const tabIndex = model.tabOf(this.layout, match.id);
    if (tabIndex < 0) return false;
    this.layout.current = tabIndex;
    this.focus(match.id);
    return true;
  }

  /** The panes of the tab at `index`. */
  panesOf(index = this.layout.current) {
    const tab = this.layout.tabs[index];
    return tab ? model.panesOf(tab.root).map((id) => this.panes.get(id)!) : [];
  }

  /** Keeps the layout and the drafts for a reload of this browser tab, and in `kept`. */
  save() {
    if (this.layout.tabs.length === 0) return;
    const agents = Object.fromEntries([...this.panes].map(([id, pane]) => [id, pane.agent]));
    const surfaces = Object.fromEntries(
      [...this.panes].filter(([, pane]) => pane.surface != null).map(([id, pane]) => [id, pane.surface]),
    );
    const prompts = Object.fromEntries(
      [...this.panes].filter(([, pane]) => pane.prompt).map(([id, pane]) => [id, pane.prompt]),
    );
    const markers = Object.fromEntries(
      [...this.panes].filter(([, pane]) => pane.markers.length > 0).map(([id, pane]) => [id, $state.snapshot(pane.markers)]),
    );
    const annotations = Object.fromEntries(
      [...this.panes].filter(([, pane]) => pane.annotations.length > 0).map(([id, pane]) => [id, $state.snapshot(pane.annotations)]),
    );
    const drafts = Object.fromEntries(
      [...this.#drafts]
        .filter(([, draft]) => draft.prompt || draft.markers.length > 0 || draft.annotations.length > 0)
        .map(([agent, draft]) => [
          agent,
          {
            prompt: draft.prompt,
            ...(draft.markers.length > 0 && { markers: $state.snapshot(draft.markers) }),
            ...(draft.annotations.length > 0 && { annotations: $state.snapshot(draft.annotations) }),
          },
        ]),
    );
    const saved = JSON.stringify({
      layout: $state.snapshot(this.layout),
      agents,
      surfaces,
      prompts,
      markers,
      annotations,
      ...(Object.keys(drafts).length > 0 && { drafts }),
    });
    try {
      sessionStorage.setItem(STORAGE_KEY, saved);
      this.kept?.setItem(STORAGE_KEY, saved);
    } catch {}
  }

  #restore(storage: Pick<Storage, "getItem">) {
    let saved: {
      layout: unknown;
      agents: Record<string, unknown>;
      surfaces?: Record<string, unknown>;
      prompts?: Record<string, unknown>;
      markers?: Record<string, unknown>;
      annotations?: Record<string, unknown>;
      drafts?: Record<string, unknown>;
    };
    try {
      saved = JSON.parse(storage.getItem(STORAGE_KEY) ?? "null");
    } catch {
      return false;
    }
    if (!saved || !model.isLayout(saved.layout)) return false;
    const layout = saved.layout;
    const ids = model.layoutPanes(layout);
    if (ids.some((id) => typeof saved.agents?.[id] !== "string" || !(saved.agents[id] as string).trim())) return false;
    this.#drafts.clear();
    if (saved.drafts && typeof saved.drafts === "object") {
      for (const [rawAgent, rawDraft] of Object.entries(saved.drafts)) {
        const agent = rootId(rawAgent.trim());
        if (!agent || !rawDraft || typeof rawDraft !== "object") continue;
        const entry = rawDraft as { prompt?: unknown; markers?: unknown; annotations?: unknown };
        const prompt = typeof entry.prompt === "string" ? entry.prompt : "";
        const markers = parseMarkers(entry.markers, prompt);
        const annotations = parseAnnotations(entry.annotations, prompt);
        if (!prompt && markers.length === 0 && annotations.length === 0) continue;
        this.#drafts.set(agent, {
          prompt,
          markers,
          annotations,
          attachments: [],
          recording: null,
          undoStack: [],
          redoStack: [],
        });
      }
    }
    const renamed = new Map(ids.map((id) => {
      const rawSurface = saved.surfaces?.[id];
      const surface = typeof rawSurface === "string" && rawSurface.trim() ? rawSurface : null;
      const pane = this.#open(rootId(saved.agents[id] as string), surface, false);
      const prompt = saved.prompts?.[id];
      if (typeof prompt === "string") pane.prompt = prompt;
      const markers = parseMarkers(saved.markers?.[id], pane.prompt);
      if (markers.length > 0) pane.markers = markers;
      const annotations = parseAnnotations(saved.annotations?.[id], pane.prompt);
      if (annotations.length > 0) pane.annotations = annotations;
      return [id, pane.id];
    }));
    model.renamePanes(layout, (id) => renamed.get(id)!);
    this.layout = layout;
    return true;
  }
}
