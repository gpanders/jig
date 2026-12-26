import { flushSync } from "svelte";
import { rootId } from "./ids.ts";
import { move, panesOf, placesOf, tabOf } from "./layout.ts";
import type { Frame, Layout, Side, Source, Target } from "./layout.ts";
import { workspace } from "./stream.ts";

const START_PX = 5;
/** How long an item stays over a tab before the tab opens. */
const OPEN_TAB_MS = 500;
/** Closer to an edge than this share of a pane, a drop splits the pane. Farther in, it swaps panes. */
const EDGE = 0.33;
/** The ID in a preview of the pane for a surface that no pane shows. */
const NEW_PANE = -1;

/** The dragged pane, tab, or surface. */
export interface Item {
  /** A pane, the tab that shows a pane, or a surface of a session. */
  source: { pane: number } | { tabOf: number } | { session: string; surface: string };
  label: string;
}

/** Moves a pane, a tab, or a surface with the pointer. */
class Drag {
  item = $state.raw<Item | null>(null);
  target = $state.raw<Target | null>(null);
  x = $state(0);
  y = $state(0);
  /** The elements of the panes and of the tab bar. */
  area: HTMLElement | null = null;
  bar: HTMLElement | null = null;

  /** The dragged tab's index, or -1. */
  readonly tab = $derived.by(() => {
    const source = this.item && this.#source(this.item);
    return source && "tab" in source ? source.tab : -1;
  });

  /** The layout after a drop on the pane under the pointer. */
  readonly preview = $derived.by((): Layout | null => {
    if (!this.item || !this.target || "tab" in this.target) return null;
    const source = this.#source(this.item);
    const layout = $state.snapshot(workspace.layout) as Layout;
    return source && move(layout, source, this.target) ? layout : null;
  });

  /** The part of the tab that the item fills in the preview. */
  readonly hole = $derived.by((): Frame | null => {
    if (!this.item || !this.preview) return null;
    const places = placesOf(this.preview);
    const moved = this.#panes(this.item).flatMap((id) => places.get(id)?.frame ?? []);
    const x = Math.min(...moved.map((frame) => frame.x));
    const y = Math.min(...moved.map((frame) => frame.y));
    return {
      x,
      y,
      w: Math.max(...moved.map((frame) => frame.x + frame.w)) - x,
      h: Math.max(...moved.map((frame) => frame.y + frame.h)) - y,
    };
  });

  /** The place of `item` in the layout, or null after it closes. */
  #source({ source }: Item): Source | null {
    if ("surface" in source) {
      if (!workspace.connections.get(rootId(source.session))?.surfaces.has(source.surface)) return null;
      return { pane: workspace.surfacePane(source.session, source.surface)?.id ?? NEW_PANE };
    }
    if ("pane" in source) return workspace.panes.has(source.pane) ? source : null;
    const tab = tabOf(workspace.layout, source.tabOf);
    return tab < 0 ? null : { tab };
  }

  #panes(item: Item): number[] {
    const source = this.#source(item);
    if (!source) return [];
    return "pane" in source ? [source.pane] : panesOf(workspace.layout.tabs[source.tab].root);
  }

  /** Starts to drag `item` once the pointer moves. */
  press(event: PointerEvent, item: Item, started = () => {}) {
    if (event.button !== 0) return;
    const { clientX, clientY } = event;
    const onMove = (moved: PointerEvent) => {
      if (Math.hypot(moved.clientX - clientX, moved.clientY - clientY) < START_PX) return;
      release();
      started();
      this.start(moved, item);
    };
    const release = () => {
      window.removeEventListener("pointermove", onMove);
      window.removeEventListener("pointerup", release);
      window.removeEventListener("pointercancel", release);
    };
    window.addEventListener("pointermove", onMove);
    window.addEventListener("pointerup", release);
    window.addEventListener("pointercancel", release);
  }

  /** Drags `item` until the pointer lifts. */
  start(event: PointerEvent, item: Item) {
    const home = workspace.layout.current;
    let over = -1;
    let timer: ReturnType<typeof setTimeout> | undefined;
    flushSync(() => (this.item = item));
    document.body.classList.add("moving-pane");
    window.getSelection()?.removeAllRanges();

    const onMove = (moved: PointerEvent) => {
      this.x = moved.clientX;
      this.y = moved.clientY;
      const next = this.#targetAt(item, moved.clientX, moved.clientY);
      if (JSON.stringify(next) !== JSON.stringify(this.target)) this.target = next;
      const tab = "tabOf" in item.source ? -1 : this.#tabAt(moved.clientX, moved.clientY);
      if (tab === over) return;
      over = tab;
      clearTimeout(timer);
      if (tab >= 0) timer = setTimeout(() => workspace.selectTab(tab), OPEN_TAB_MS);
    };
    const swallow = (click: MouseEvent) => {
      click.stopPropagation();
      click.preventDefault();
    };
    const released = () => {
      window.removeEventListener("pointerup", released);
      window.removeEventListener("pointercancel", released);
      setTimeout(() => window.removeEventListener("click", swallow, true));
    };
    const finish = (drop: boolean) => {
      window.removeEventListener("pointermove", onMove);
      window.removeEventListener("pointerup", onUp);
      window.removeEventListener("pointercancel", onCancel);
      window.removeEventListener("keydown", onKey, true);
      clearTimeout(timer);
      document.body.classList.remove("moving-pane");
      const target = drop ? this.target : null;
      const source = this.#source(item);
      const moved = target && source && ("surface" in item.source
        ? workspace.moveSurface(item.source.session, item.source.surface, target)
        : workspace.move(source, target));
      if (!moved) workspace.selectTab(home);
      this.item = null;
      this.target = null;
      window.addEventListener("click", swallow, { capture: true, once: true });
    };
    const onUp = () => {
      finish(true);
      released();
    };
    const onCancel = () => {
      finish(false);
      released();
    };
    const onKey = (key: KeyboardEvent) => {
      if (key.key !== "Escape") return;
      key.preventDefault();
      key.stopPropagation();
      finish(false);
      window.addEventListener("pointerup", released);
      window.addEventListener("pointercancel", released);
    };
    window.addEventListener("pointermove", onMove);
    window.addEventListener("pointerup", onUp);
    window.addEventListener("pointercancel", onCancel);
    window.addEventListener("keydown", onKey, true);
    onMove(event);
  }

  #tabs(): DOMRect[] {
    return [...(this.bar?.querySelectorAll(":scope > .tab") ?? [])].map((tab) => tab.getBoundingClientRect());
  }

  #tabAt(x: number, y: number): number {
    return this.#tabs().findIndex((tab) => x >= tab.left && x < tab.right && y >= tab.top && y < tab.bottom);
  }

  #targetAt(item: Item, clientX: number, clientY: number): Target | null {
    const bar = this.bar?.getBoundingClientRect();
    if (bar && clientX >= bar.left && clientY >= bar.top && clientY < bar.bottom) {
      const tabs = this.#tabs();
      const index = tabs.findIndex((tab) => clientX < tab.left + tab.width / 2);
      return { tab: index < 0 ? tabs.length : index };
    }
    const area = this.area?.getBoundingClientRect();
    if (!area) return null;
    const { layout } = workspace;
    const source = this.#source(item);
    if (!source) return null;
    if ("tab" in source && source.tab === layout.current && layout.tabs.length > 1 && clientY >= area.top) {
      workspace.selectTab(source.tab > 0 ? source.tab - 1 : 1);
    }
    const x = (clientX - area.left) / area.width;
    const y = (clientY - area.top) / area.height;
    const moved = this.#panes(item);
    const places = placesOf(layout);
    for (const [pane, { frame, visible }] of places) {
      if (!visible || moved.includes(pane)) continue;
      const u = (x - frame.x) / frame.w;
      const v = (y - frame.y) / frame.h;
      if (u < 0 || u >= 1 || v < 0 || v >= 1) continue;
      const sides: [Side, number][] = [["left", u], ["right", 1 - u], ["top", v], ["bottom", 1 - v]];
      const [side, distance] = sides.reduce((a, b) => (b[1] < a[1] ? b : a));
      if (distance > EDGE && "pane" in source && places.get(source.pane)?.visible) return { swap: pane };
      return { pane, side };
    }
    return null;
  }
}

export const drag = new Drag();
