<script lang="ts">
  import { flushSync } from "svelte";
  import { rootId } from "./ids.ts";
  import type { Tab } from "./layout.ts";
  import { listen } from "./listen.ts";
  import { highestProgramState, liveOf, programStatusOf, programTitles, type ProgramState } from "./live.ts";
  import { sidebar } from "./sidebar/store.svelte.ts";
  import StatusMark from "./StatusMark.svelte";
  import { drag } from "./drag.svelte.ts";
  import { workspace } from "./stream.ts";

  const DRAG_THRESHOLD = 5;
  /** How far below the tab bar a tab leaves it, in pixels. */
  const LEAVE_PX = 12;
  const SLIDE_EASING = "transform 160ms cubic-bezier(0.2, 0, 0, 1)";

  let tablist = $state<HTMLElement | null>(null);
  let draggingTab = $state<Tab | null>(null);
  let dragOffset = $state(0);
  let settlingTab = $state<Tab | null>(null);
  let suppressClick = false;
  let settleTimer: ReturnType<typeof setTimeout> | null = null;

  const tabs = $derived(workspace.layout.tabs.map((tab, index) => {
    const panes = workspace.panesOf(index);
    const focused = workspace.panes.get(tab.focused);
    const agent = focused?.agent ?? "";
    let blocked: string | null = null;
    const states: ProgramState[] = panes.map((pane) => {
      if (pane.surface != null) return "idle";
      const key = rootId(pane.agent);
      const turn = pane.connection.turn(pane.agent);
      if (turn.waiting) {
        if (!blocked) blocked = turn.waiting;
        return "blocked";
      }
      if (pane.feed?.running) return "working";
      return programStatusOf(liveOf(turn, pane.connection.runningJobs(key).length), Boolean(key && sidebar.unread.has(key))).state;
    });
    const state = highestProgramState(states);
    const title = state === "blocked" ? (blocked || programTitles.blocked) : programTitles[state];
    const label = focused?.surface != null
      ? (focused.connection.surfaces.get(focused.surface)?.title || focused.surface)
      : (focused?.connection.title(agent) || focused?.connection.agents.get(agent)?.name || "Untitled");
    return {
      ref: tab,
      label,
      state,
      title,
    };
  }));

  const insertAt = $derived(drag.target && "tab" in drag.target ? drag.target.tab : -1);

  function tabElements(list: HTMLElement): HTMLElement[] {
    return [...list.querySelectorAll<HTMLElement>(":scope > .tab")];
  }

  function startDrag(event: PointerEvent, ref: Tab) {
    if (event.button !== 0) return;
    if (settleTimer) {
      clearTimeout(settleTimer);
      settleTimer = null;
      settlingTab = null;
    }
    const startX = event.clientX;
    let anchorX = startX;
    let active = false;

    const clampOffset = (list: HTMLElement, el: HTMLElement, raw: number) => {
      const min = -el.offsetLeft;
      const max = Math.max(0, list.scrollWidth - el.offsetWidth) - el.offsetLeft;
      return Math.min(Math.max(raw, min), max);
    };

    const onMove = (move: PointerEvent) => {
      const list = tablist;
      if (!list) return;
      if (move.clientY > list.getBoundingClientRect().bottom + LEAVE_PX) {
        onEnd();
        const index = workspace.layout.tabs.indexOf(ref);
        if (index >= 0) drag.start(move, { source: { tabOf: ref.focused }, label: tabs[index].label });
        return;
      }
      if (!active) {
        if (Math.abs(move.clientX - startX) < DRAG_THRESHOLD) return;
        active = true;
        suppressClick = true;
        flushSync(() => {
          draggingTab = ref;
        });
      }

      const currentIndex = workspace.layout.tabs.indexOf(ref);
      if (currentIndex < 0) return;
      let items = tabElements(list);
      const draggedEl = items[currentIndex];
      if (!draggedEl) return;

      const listRect = list.getBoundingClientRect();
      const pointerX = move.clientX - listRect.left + list.scrollLeft;

      let target = currentIndex;
      for (let i = 0; i < items.length; i++) {
        if (i === currentIndex) continue;
        const mid = items[i].offsetLeft + items[i].offsetWidth / 2;
        if (i < currentIndex && pointerX < mid) {
          target = i;
          break;
        }
        if (i > currentIndex && pointerX > mid) {
          target = i;
        }
      }

      if (target !== currentIndex) {
        const beforeTabs = [...workspace.layout.tabs];
        const beforeLeft = new Map<Tab, number>();
        for (let i = 0; i < beforeTabs.length; i++) {
          if (items[i]) beforeLeft.set(beforeTabs[i], items[i].offsetLeft);
        }

        flushSync(() => {
          workspace.moveTab(currentIndex, target);
        });

        items = tabElements(list);
        const afterTabs = workspace.layout.tabs;
        for (let i = 0; i < afterTabs.length; i++) {
          const itemTab = afterTabs[i];
          const el = items[i];
          const prev = beforeLeft.get(itemTab);
          if (!el || prev === undefined) continue;
          const delta = prev - el.offsetLeft;
          if (itemTab === ref) {
            anchorX -= delta;
          } else if (delta !== 0) {
            el.style.transition = "none";
            el.style.transform = `translateX(${delta}px)`;
            void el.offsetWidth;
            el.style.transition = SLIDE_EASING;
            el.style.transform = "";
          }
        }
      }

      const currentEl = items[workspace.layout.tabs.indexOf(ref)];
      if (currentEl) dragOffset = clampOffset(list, currentEl, move.clientX - anchorX);
    };

    const onEnd = () => {
      window.removeEventListener("pointermove", onMove);
      window.removeEventListener("pointerup", onEnd);
      window.removeEventListener("pointercancel", onEnd);
      if (active) {
        const dropped = ref;
        const lastOffset = dragOffset;
        const list = tablist;
        const droppedEl = list ? tabElements(list)[workspace.layout.tabs.indexOf(dropped)] : undefined;
        draggingTab = null;
        settlingTab = dropped;
        dragOffset = 0;
        if (droppedEl && Math.abs(lastOffset) > 0.5) {
          droppedEl.style.transition = "none";
          droppedEl.style.transform = `translateX(${lastOffset}px)`;
          void droppedEl.offsetWidth;
          droppedEl.style.transition = SLIDE_EASING;
          droppedEl.style.transform = "";
        }
        settleTimer = setTimeout(() => {
          if (settlingTab === dropped) settlingTab = null;
          settleTimer = null;
          if (list) {
            for (const el of tabElements(list)) {
              el.style.transition = "";
              el.style.transform = "";
            }
          }
        }, 180);
        setTimeout(() => {
          suppressClick = false;
        }, 0);
      } else {
        draggingTab = null;
        dragOffset = 0;
      }
    };

    window.addEventListener("pointermove", onMove);
    window.addEventListener("pointerup", onEnd);
    window.addEventListener("pointercancel", onEnd);
  }

  $effect(() => {
    document.body.classList.toggle("reordering-tabs", draggingTab !== null);
    return () => document.body.classList.remove("reordering-tabs");
  });
</script>

{#if tabs.length > 1 || drag.item}
  <div class="tabs" class:dragging={draggingTab !== null} role="tablist" bind:this={() => tablist, (element) => (drag.bar = tablist = element)}>
    {#each tabs as tab, index (tab.ref)}
      {#if insertAt === index}<div class="slot between"></div>{/if}
      <div
        class="tab"
        class:current={index === workspace.layout.current}
        class:blocked={tab.state === "blocked"}
        class:dragging={draggingTab === tab.ref}
        class:settling={settlingTab === tab.ref}
        class:moving={drag.tab === index}
        style:transform={draggingTab === tab.ref ? `translateX(${dragOffset}px)` : undefined}
      >
        <button
          role="tab"
          aria-selected={index === workspace.layout.current}
          {@attach listen("pointerdown", (event) => startDrag(event, tab.ref))}
          onclick={() => {
            if (suppressClick) return;
            workspace.selectTab(index);
          }}
        >
          <span class="grip" aria-hidden="true">⋮⋮</span>
          <span class="number">{index + 1}</span>
          <span class="label">{tab.label}</span>
          {#if tab.state !== "idle"}
            <span class="tab-dot {tab.state}" title={tab.title}>{#if tab.state === "jobs"}<StatusMark state="background" />{/if}</span>
          {/if}
        </button>
        <button class="close" title="Close tab" aria-label={`Close tab ${index + 1}`} onclick={() => workspace.closeTab(index)}>×</button>
      </div>
    {/each}
    {#if insertAt === tabs.length}<div class="slot">{drag.item?.label}</div>{/if}
    <button
      type="button"
      class="icon-button new-tab"
      title="New tab"
      aria-label="New tab"
      onclick={() => workspace.newTab()}
    >
      <svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" aria-hidden="true">
        <path d="M10 4.5v11M4.5 10h11" />
      </svg>
    </button>
  </div>
{/if}

<style>
  .tabs {
    position: relative; display: flex; align-items: center; gap: 2px; padding: 3px 12px 0;
    border-bottom: 1px solid var(--line); font-size: var(--smaller); overflow-x: auto;
  }
  .tabs.dragging { user-select: none; }
  :global(body.reordering-tabs) { cursor: grabbing; user-select: none; }
  .tab {
    position: relative; display: flex; align-items: center;
    border-bottom: 2px solid transparent; border-radius: 6px 6px 0 0;
    color: var(--muted); will-change: transform;
  }
  .tab.current { border-bottom-color: var(--accent); color: var(--fg); }
  .tab.blocked { background: color-mix(in srgb, var(--warning-dot, var(--warning)) 14%, transparent); color: var(--fg); }
  .tab.blocked:not(.current) { border-bottom-color: var(--warning-dot, var(--warning)); }
  .tab.dragging {
    z-index: 2; background: var(--bg); color: var(--fg);
    box-shadow: 0 3px 10px rgb(0 0 0 / 18%), 0 0 0 1px color-mix(in srgb, var(--accent) 45%, var(--line));
    transition: none;
  }
  .tab.settling { z-index: 2; }
  .tab.moving { opacity: .4; }
  .slot {
    border: 1px dashed var(--accent); border-radius: 6px 6px 0 0; padding: 4px 10px; white-space: nowrap;
    max-width: 24ch; overflow: hidden; text-overflow: ellipsis; color: var(--accent);
    background: color-mix(in srgb, var(--accent) 12%, transparent);
  }
  .slot.between { align-self: stretch; width: 0; margin-right: -2px; padding: 0; border: 0; border-radius: 0; box-shadow: 0 0 0 1px var(--accent); }
  .tab button { border: 0; border-radius: 4px; padding: 4px 6px; display: flex; align-items: center; gap: 6px; white-space: nowrap; }
  .tabs.dragging .tab button { cursor: grabbing; }
  .grip { color: var(--faint); font-size: 10px; letter-spacing: -2px; opacity: 0; transition: opacity .12s; margin-right: -2px; }
  .tab:hover .grip, .tab.dragging .grip { opacity: .85; }
  .number { color: var(--faint); font-variant-numeric: tabular-nums; }
  .label { max-width: 20ch; overflow: hidden; text-overflow: ellipsis; }
  .tab-dot { width: 7px; height: 7px; border-radius: 50%; flex-shrink: 0; }
  .tab-dot.working { background: var(--accent); animation: pulse 1.6s ease-in-out infinite; }
  .tab-dot.blocked {
    background: var(--warning-dot, var(--warning));
    box-shadow: 0 0 0 2px color-mix(in srgb, var(--warning-dot, var(--warning)) 32%, transparent);
  }
  .tab-dot.error { background: var(--error); }
  .tab-dot.done { background: var(--added); }
  .tab-dot.jobs { display: grid; place-content: center; color: var(--muted); --ring-size: 8px; --ring-stroke: 2.2; }
  .close { padding: 2px 6px; color: var(--muted); }
  .new-tab { padding: 3px; flex-shrink: 0; }
  .new-tab svg { width: 12px; height: 12px; }
</style>
