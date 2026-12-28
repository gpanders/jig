<script lang="ts">
  import { tick } from "svelte";
  import { usePane } from "./context.ts";
  import { drag } from "./drag.svelte.ts";
  import { listen } from "./listen.ts";
  import { agentState, stateLabel } from "./live.ts";
  import { small } from "./state.svelte.ts";
  import StatusMark from "./StatusMark.svelte";
  import { workspace } from "./stream.ts";
  import { formatElapsed, ticker } from "./time.svelte.ts";

  const pane = usePane();
  const connection = $derived(pane.connection);
  const surface = $derived(pane.surface != null ? connection.surfaces.get(pane.surface) ?? null : null);
  const surfaceList = $derived([...connection.surfaces.values()]);
  const info = $derived(pane.surface == null ? connection.agents.get(pane.agent) : undefined);
  const title = $derived(pane.surface == null ? connection.title(pane.agent) : (surface?.title || pane.surface || ""));
  const turn = $derived(connection.turn(pane.agent));
  const started = $derived(pane.surface == null ? turn.started_ms : null);
  const clock = ticker(() => started != null);
  const status = $derived(agentState(turn, connection.hasRunningJobs(pane.agent)));
  const focused = $derived(workspace.focused === pane);
  const zoomed = $derived(workspace.tab?.zoomed ?? false);
  let confirmingDelete = $state(false);
  let menuOpen = $state(false);
  let headerEl: HTMLDivElement | undefined = $state();
  let triggerEl: HTMLButtonElement | undefined = $state();
  let menuEl: HTMLDivElement | undefined = $state();

  $effect(() => {
    void pane.surface;
    confirmingDelete = false;
    menuOpen = false;
  });

  $effect(() => {
    if (surfaceList.length <= 1) menuOpen = false;
  });

  $effect(() => {
    if (!menuOpen) return;
    const onPointerDown = (event: PointerEvent) => {
      const target = event.target as Node | null;
      if (target && (triggerEl?.contains(target) || menuEl?.contains(target))) return;
      menuOpen = false;
    };
    const onBlur = () => {
      menuOpen = false;
    };
    document.addEventListener("pointerdown", onPointerDown, true);
    window.addEventListener("blur", onBlur);
    return () => {
      document.removeEventListener("pointerdown", onPointerDown, true);
      window.removeEventListener("blur", onBlur);
    };
  });

  const movable = $derived(!small.current);

  function press(event: PointerEvent) {
    if ((event.target as Element).closest("button, select, .surface-dropdown")) return;
    drag.press(event, { source: { pane: pane.id }, label: title || info?.name || "Untitled" });
  }

  async function openMenu() {
    menuOpen = true;
    await tick();
    const active = menuEl?.querySelector<HTMLButtonElement>('[aria-selected="true"]') ?? menuEl?.querySelector<HTMLButtonElement>('[role="option"]');
    active?.focus({ preventScroll: true });
  }

  function toggleMenu() {
    if (menuOpen) {
      menuOpen = false;
    } else {
      void openMenu();
    }
  }

  function selectSurface(id: string) {
    menuOpen = false;
    if (id !== pane.surface) pane.showSurface(id, connection);
    triggerEl?.focus({ preventScroll: true });
  }

  function handleTriggerKeydown(event: KeyboardEvent) {
    if (event.key === "ArrowDown" || event.key === "ArrowUp") {
      event.preventDefault();
      if (!menuOpen) void openMenu();
    } else if (event.key === "Escape" && menuOpen) {
      event.preventDefault();
      menuOpen = false;
    }
  }

  function handleMenuKeydown(event: KeyboardEvent) {
    const items = [...(menuEl?.querySelectorAll<HTMLButtonElement>('[role="option"]') ?? [])];
    if (items.length === 0) return;
    const current = items.indexOf(document.activeElement as HTMLButtonElement);
    if (event.key === "Escape") {
      event.preventDefault();
      menuOpen = false;
      triggerEl?.focus({ preventScroll: true });
    } else if (event.key === "ArrowDown") {
      event.preventDefault();
      items[(current + 1) % items.length]?.focus({ preventScroll: true });
    } else if (event.key === "ArrowUp") {
      event.preventDefault();
      items[(current - 1 + items.length) % items.length]?.focus({ preventScroll: true });
    } else if (event.key === "Home") {
      event.preventDefault();
      items[0]?.focus({ preventScroll: true });
    } else if (event.key === "End") {
      event.preventDefault();
      items[items.length - 1]?.focus({ preventScroll: true });
    } else if (event.key === "Tab") {
      menuOpen = false;
    }
  }

  function confirmDeleteSurface() {
    const id = pane.surface;
    confirmingDelete = false;
    if (id != null) connection.request("surface_remove", id);
  }

  function handleConfirmKeydown(event: KeyboardEvent) {
    if (event.key === "Escape") {
      event.preventDefault();
      confirmingDelete = false;
      headerEl?.querySelector<HTMLButtonElement>(".surface-delete")?.focus();
    }
  }
</script>

<div class="header" class:focused class:movable bind:this={headerEl} {@attach movable && listen("pointerdown", press)}>
  {#if pane.surface != null}
    <span class="surface-badge">surface</span>
    {#if surfaceList.length > 1}
      <button
        type="button"
        class="surface-select"
        class:open={menuOpen}
        aria-label="Switch surface"
        aria-haspopup="listbox"
        aria-expanded={menuOpen}
        title={title}
        bind:this={triggerEl}
        onclick={toggleMenu}
        onkeydown={handleTriggerKeydown}
      >
        <span class="surface-select-label">{title}</span>
        <svg class="surface-select-chevron" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
          <path d="m4 6 4 4 4-4" />
        </svg>
      </button>
      {#if menuOpen}
        <div
          class="surface-dropdown"
          role="listbox"
          tabindex="-1"
          aria-label="Switch surface"
          bind:this={menuEl}
          onkeydown={handleMenuKeydown}
        >
          {#each surfaceList as item (item.id)}
            {@const active = item.id === pane.surface}
            <button
              type="button"
              role="option"
              aria-selected={active}
              class="surface-option"
              class:active
              onclick={() => selectSurface(item.id)}
            >
              <span class="surface-option-check" aria-hidden="true">
                {#if active}
                  <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
                    <path d="m3.5 8.5 3 3 6-6.5" />
                  </svg>
                {/if}
              </span>
              <span class="surface-option-body">
                <span class="surface-option-title">{item.title || item.id}</span>
                {#if (item.title && item.title !== item.id) || item.version > 1}
                  <span class="surface-option-meta">{item.title && item.title !== item.id ? item.id : ""}{item.title && item.title !== item.id && item.version > 1 ? " · " : ""}{item.version > 1 ? `v${item.version}` : ""}</span>
                {/if}
              </span>
            </button>
          {/each}
        </div>
      {/if}
    {:else}
      <span class="name" title={title}>{title}</span>
    {/if}
    {#if surface && surface.version > 1}<span class="version">v{surface.version}</span>{/if}
    <span class="grow"></span>
    {#if confirmingDelete}
      <span class="surface-confirm">
        <button type="button" class="confirm-yes" onclick={confirmDeleteSurface} onkeydown={handleConfirmKeydown}>Delete</button>
        <button type="button" class="confirm-no" onclick={() => (confirmingDelete = false)} onkeydown={handleConfirmKeydown}>Cancel</button>
      </span>
    {:else}
      <button
        class="icon-button surface-delete"
        title={`Delete surface "${title}"`}
        aria-label={`Delete surface ${title}`}
        onclick={() => (confirmingDelete = true)}
      >
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
          <path d="M4 7h16M9 7V5a1 1 0 0 1 1-1h4a1 1 0 0 1 1 1v2M6 7l1 13a1 1 0 0 0 1 1h8a1 1 0 0 0 1-1l1-13" />
        </svg>
      </button>
    {/if}
    <button
      class="icon-button"
      title="Open surface in new tab"
      aria-label="Open surface in new tab"
      onclick={() => workspace.newSurfaceTab(connection.root || pane.agent, pane.surface!)}
    >
      <svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round">
        <rect x="3" y="4" width="14" height="12" rx="1.5" /><path d="M10 7.5v5M7.5 10h5" />
      </svg>
    </button>
  {:else}
    <span class="mark {status}" title={stateLabel(status)}>{#if status === "jobs"}<StatusMark state="background" />{/if}</span>
    <span class="name">{info?.name ?? (pane.agent === connection.root ? "main" : pane.agent.split("/").pop())}</span>
    {#if title && title !== info?.name}<span class="title">{title}</span>{/if}
    <span class="state {status}">{stateLabel(status)}{#if started != null}{" · "}{formatElapsed(clock.now - started)}{/if}</span>
    <span class="grow"></span>
    <button class="icon-button" title="Split right" aria-label="Split right" onclick={() => workspace.split("row", pane.agent, pane.id)}>
      <svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.6"><rect x="3" y="4" width="14" height="12" rx="1.5" /><path d="M10 4v12" /></svg>
    </button>
    <button class="icon-button" title="Split down" aria-label="Split down" onclick={() => workspace.split("column", pane.agent, pane.id)}>
      <svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.6"><rect x="3" y="4" width="14" height="12" rx="1.5" /><path d="M3 10h14" /></svg>
    </button>
  {/if}
  {#if !small.current}
    <button
      class="icon-button"
      title={zoomed && focused ? "Unzoom" : "Zoom"}
      aria-label={zoomed && focused ? "Unzoom" : "Zoom"}
      onclick={() => {
        workspace.focus(pane.id);
        workspace.zoom();
      }}
    >
      <svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round">
        {#if zoomed && focused}<path d="M8 3v5H3M12 3v5h5M8 17v-5H3M12 17v-5h5" />{:else}<path d="M3 8V3h5M17 8V3h-5M3 12v5h5M17 12v5h-5" />{/if}
      </svg>
    </button>
  {/if}
  <button class="icon-button" title="Close pane" aria-label="Close pane" onclick={() => workspace.close(pane.id)}>
    <svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round"><path d="m5 5 10 10M15 5 5 15" /></svg>
  </button>
</div>

<style>
  .header {
    position: relative;
    display: flex; align-items: center; gap: 8px; padding: 3px 8px 3px 12px; min-height: 30px;
    border-bottom: 1px solid var(--line); font-size: var(--smaller); color: var(--muted); background: var(--panel);
  }
  .header.focused { color: var(--fg); background: var(--soft); }
  .header.movable { cursor: grab; user-select: none; touch-action: none; }
  .header > * { white-space: nowrap; }
  .name { font-weight: 600; overflow: hidden; text-overflow: ellipsis; min-width: 0; }
  .surface-badge {
    font-size: 0.72rem; text-transform: uppercase; letter-spacing: 0.04em;
    color: var(--accent); background: color-mix(in srgb, var(--accent) 12%, transparent);
    border-radius: 4px; padding: 1px 5px; font-weight: 600; flex-shrink: 0;
  }
  .surface-select {
    display: inline-flex;
    align-items: center;
    gap: 5px;
    font: inherit;
    font-weight: 600;
    color: inherit;
    background: transparent;
    border: 1px solid transparent;
    border-radius: 6px;
    padding: 2px 6px;
    margin-left: -4px;
    min-width: 0;
    flex: 0 1 auto;
    cursor: pointer;
    text-align: left;
  }
  .surface-select:hover, .surface-select.open {
    background: var(--hover);
    border-color: var(--line);
  }
  .surface-select-label {
    min-width: 0;
    overflow: hidden;
    text-overflow: ellipsis;
  }
  .surface-select-chevron {
    width: 12px;
    height: 12px;
    flex-shrink: 0;
    color: var(--muted);
    transition: transform 120ms ease;
  }
  .surface-select.open .surface-select-chevron {
    transform: rotate(180deg);
  }
  .surface-dropdown {
    position: absolute;
    top: calc(100% + 4px);
    left: 8px;
    min-width: min(260px, calc(100% - 16px));
    max-width: min(480px, calc(100% - 16px));
    max-height: 60vh;
    overflow-y: auto;
    z-index: 40;
    display: flex;
    flex-direction: column;
    gap: 2px;
    padding: 5px;
    background: var(--bg);
    color: var(--fg);
    border: 1px solid var(--line);
    border-radius: 10px;
    box-shadow: 0 8px 24px rgb(0 0 0 / 16%);
    white-space: normal;
  }
  .surface-option {
    display: flex;
    align-items: flex-start;
    gap: 6px;
    width: 100%;
    border: 0;
    border-radius: 7px;
    padding: 6px 8px;
    background: transparent;
    color: var(--fg);
    font: inherit;
    text-align: left;
    cursor: pointer;
  }
  .surface-option:hover, .surface-option:focus-visible {
    background: var(--soft);
    outline: none;
  }
  .surface-option.active {
    background: color-mix(in srgb, var(--accent) 12%, transparent);
  }
  .surface-option-check {
    width: 14px;
    height: 16px;
    flex-shrink: 0;
    display: inline-flex;
    align-items: center;
    justify-content: center;
    color: var(--accent);
  }
  .surface-option-check svg { width: 13px; height: 13px; }
  .surface-option-body {
    flex: 1;
    min-width: 0;
    display: flex;
    flex-direction: column;
    gap: 1px;
  }
  .surface-option-title {
    font-weight: 500;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .surface-option.active .surface-option-title { font-weight: 600; }
  .surface-option-meta {
    font-size: 0.72rem;
    color: var(--muted);
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .version { color: var(--faint); font-variant-numeric: tabular-nums; flex-shrink: 0; }
  .title { overflow: hidden; text-overflow: ellipsis; min-width: 0; }
  .state { font-variant-numeric: tabular-nums; flex-shrink: 0; }
  .grow { flex: 1; }
  .icon-button { flex-shrink: 0; }
  .icon-button svg { width: 12px; height: 12px; }
  .surface-delete:hover { color: var(--error); }
  .surface-confirm { display: inline-flex; align-items: center; gap: 4px; flex-shrink: 0; }
  .confirm-yes, .confirm-no { padding: 1px 7px; font-size: var(--smaller); }
  .confirm-yes { border-color: var(--error); color: var(--error); }
  @media (max-width: 760px) {
    .header { gap: 4px; padding: 3px 6px 3px 10px; }
    .surface-badge { display: none; }
    .grow { display: none; }
    .surface-select { flex: 1 1 auto; margin-left: 0; }
    .name { flex: 1 1 auto; }
  }
  .mark { width: 7px; height: 7px; border-radius: 50%; background: var(--faint); flex-shrink: 0; }
  .mark.running { background: var(--accent); }
  .mark.jobs { display: grid; place-content: center; background: none; color: var(--muted); --ring-size: 8px; --ring-stroke: 2.2; }
  .mark.waiting {
    background: var(--warning-dot, var(--warning));
    box-shadow: 0 0 0 2px color-mix(in srgb, var(--warning-dot, var(--warning)) 30%, transparent);
  }
  .mark.failed { background: var(--error); }
  .state.waiting { color: var(--warning); font-weight: 500; }
  .state.idle { color: var(--faint); }
</style>
