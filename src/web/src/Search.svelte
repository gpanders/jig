<script lang="ts" module>
  import { search } from "./search.svelte.ts";
  import { workspace } from "./stream.ts";

  /** Closes the search and focuses the prompt of the focused pane. */
  export function closeSearch() {
    search.close();
    workspace.focused?.element?.querySelector<HTMLElement>("textarea")?.focus();
  }
</script>

<script lang="ts">
  import { tick, untrack } from "svelte";
  import Icon from "./Icon.svelte";
  import { agentNumber } from "./ids.ts";
  import { labelFor } from "./keys.ts";
  import { listen } from "./listen.ts";
  import type { Pane } from "./pane.svelte.ts";
  import { filters, type SearchHit, type SearchKind } from "./search.svelte.ts";
  import { app, SEARCH_WIDTH } from "./state.svelte.ts";
  import { clock } from "./transcript/model.svelte.ts";

  let { pane }: { pane: Pane } = $props();

  const kindLabels: Record<SearchKind, string> = {
    user_message: "You", reply: "Reply", thinking: "Thinking", tool_call: "Call", tool_result: "Output",
    post: "Post", compaction: "Compaction",
  };

  let root = $state<HTMLElement>();
  let input = $state<HTMLInputElement>();
  let list = $state<HTMLElement>();
  let width = $state(app.look.searchWidth);
  let dragging = $state(false);

  const shortcut = $derived(labelFor(app.options.keys, "web.search"));
  const status = $derived.by(() => {
    if (search.error) return search.error;
    if (search.hits.length > 0) return `${search.index + 1} of ${search.count}`;
    if (!search.query) return "";
    return search.busy ? "…" : "No matches";
  });

  $effect(() => {
    void [search.open, search.wide];
    if (!untrack(() => root)?.contains(document.activeElement)) untrack(() => input)?.focus();
  });

  $effect(() => {
    if (search.open && search.covered !== null && search.scope !== search.covered) untrack(() => search.changed());
  });

  $effect.pre(() => {
    void search.hits;
    const view = untrack(() => list);
    const row = view?.querySelector('[aria-current="true"]');
    if (!view || !row) return;
    const { top } = row.getBoundingClientRect();
    void tick().then(() => {
      if (row.isConnected) view.scrollTop += row.getBoundingClientRect().top - top;
    });
  });

  $effect(() => {
    void [search.current, search.byAgent, list];
    void tick().then(() => list?.querySelector('[aria-current="true"]')?.scrollIntoView({ block: "nearest" }));
  });

  function keydown(event: KeyboardEvent) {
    if (event.isComposing) return;
    if (event.key === "ArrowDown") search.step("newer");
    else if (event.key === "ArrowUp") search.step("older");
    else if (event.key !== "Enter") return;
    else if (event.shiftKey) search.step("newer");
    else search.next();
    event.preventDefault();
  }

  /** Focuses the search field after a click with the mouse. The keyboard keeps focus on the control. */
  function focusAfterMouse(event: MouseEvent) {
    if (event.detail > 0) input?.focus();
  }

  function agentName(id: string) {
    const number = agentNumber(id);
    return pane.connection.title(id) || (number === 0 ? "Main agent" : `Agent ${number}`);
  }

  function when(time: number) {
    return clock(time, new Date(time).toDateString() !== new Date().toDateString());
  }

  function fold(agent: string, open: boolean) {
    if (open) search.collapsed.delete(agent);
    else search.collapsed.add(agent);
  }

  function resize(event: PointerEvent) {
    const edge = event.currentTarget as HTMLElement;
    const { right } = edge.parentElement!.getBoundingClientRect();
    edge.setPointerCapture(event.pointerId);
    dragging = true;
    edge.onpointermove = (move) => (width = Math.round(Math.min(Math.max(right - move.clientX, 260), innerWidth * 0.6)));
    edge.onpointerup = edge.onpointercancel = () => {
      edge.onpointermove = edge.onpointerup = edge.onpointercancel = null;
      dragging = false;
      app.look.searchWidth = width;
    };
  }

  function resetWidth() {
    width = SEARCH_WIDTH;
    app.look.searchWidth = width;
  }

  $effect(() => {
    document.body.classList.toggle("resizing", dragging);
    return () => document.body.classList.remove("resizing");
  });
</script>

{#snippet match(at: number)}
  {@const hit: SearchHit = search.hits[at]}
  <li>
    <button type="button" class="match" aria-current={at === search.index} onclick={() => search.pick(at)}>
      <span class="meta">
        <span class="kind {hit.kind}">{kindLabels[hit.kind]}</span>
        {#if search.wide && !search.byAgent}<span class="agent">{agentName(hit.agent)}</span>{/if}
        <time datetime={new Date(hit.time).toISOString()}>{when(hit.time)}</time>
      </span>
      <span class="snippet">{hit.snippet?.before ?? ""}<mark>{hit.snippet?.match ?? ""}</mark>{hit.snippet?.after ?? ""}</span>
    </button>
  </li>
{/snippet}

{#if search.open}
  <search bind:this={root} class={search.listed ? "side" : "bar"} aria-label="Transcript" style:width={search.listed ? `${width}px` : null}>
    {#if search.listed}
      <!-- svelte-ignore a11y_no_static_element_interactions -->
      <div
        class="edge"
        class:dragging
        role="separator"
        aria-orientation="vertical"
        title="Drag to resize. Double-click to reset."
        {@attach listen("pointerdown", resize)}
        ondblclick={resetWidth}
      ></div>
    {/if}
    <div class="line">
      <input
        type="text"
        bind:this={input}
        bind:value={search.query}
        placeholder={search.wide ? "Search all agents" : "Search this agent"}
        aria-label="Search the transcript"
        autocomplete="off"
        spellcheck="false"
        maxlength="1024"
        oninput={() => search.changed()}
        onkeydown={keydown}
      />
      <span class="count" role="status">{status}</span>
      <button type="button" aria-label="Previous match" title="Previous match (Enter)" onclick={() => search.step("older")}>↑</button>
      <button type="button" aria-label="Next match" title="Next match (Shift+Enter)" onclick={() => search.step("newer")}>↓</button>
      <button
        type="button"
        class="expand"
        aria-label="List of matches"
        aria-expanded={search.listed}
        title={search.listed ? "Hide the list" : "Show the matches in a list"}
        onclick={(event) => {
          search.setListed(!search.listed);
          focusAfterMouse(event);
        }}
      >
        <svg viewBox="0 0 16 16" width="15" height="15" fill="none" stroke="currentColor" stroke-width="1.3" aria-hidden="true">
          <rect x="1.5" y="2.5" width="13" height="11" rx="1.5" /><path d="M9.5 2.5v11M11.3 5.5h1.4M11.3 8h1.4M11.3 10.5h1.4" />
        </svg>
      </button>
      <button type="button" aria-label="Close search" title="Close (Esc)" onclick={closeSearch}>✕</button>
    </div>
    <div class="options">
      <div class="choices" role="radiogroup" aria-label="Search in">
        {#each filters as { label }, at (label)}
          <label><input type="radio" name="search-filter-{pane.id}" value={at} bind:group={search.filter} onchange={() => search.changed()} />{label}</label>
        {/each}
      </div>
      <label class="scope" title={shortcut ? `Search every agent in the session (${shortcut})` : "Search every agent in the session"}>
        <input type="checkbox" checked={search.wide} onchange={(event) => search.setWide(event.currentTarget.checked)} onclick={focusAfterMouse} />All agents
      </label>
    </div>
    {#if search.listed}
      {#if search.wide}
        <div class="options sort">
          <div class="choices" role="radiogroup" aria-label="Order of matches">
            <label><input type="radio" name="search-sort-{pane.id}" value={true} bind:group={search.byAgent} />By agent</label>
            <label><input type="radio" name="search-sort-{pane.id}" value={false} bind:group={search.byAgent} />By time</label>
          </div>
        </div>
      {/if}
      <div class="results" bind:this={list}>
        {#if search.cursor}
          <button type="button" class="more" disabled={search.busy} onclick={() => search.more()}>Load older matches</button>
        {/if}
        {#if !search.query && search.filter === 0 && search.hits.length > 0}<p class="note">Recent prompts</p>{/if}
        {#each search.groups as { agent, at } (agent)}
          {#if agent === null}
            <ul>{#each at as index (index)}{@render match(index)}{/each}</ul>
          {:else}
            {@const open = !search.collapsed.has(agent)}
            <details {open} ontoggle={(event) => fold(agent, event.currentTarget.open)}>
              <summary>
                <Icon name={open ? "chevron-down" : "chevron-right"} class="chevron" />
                <span class="agent">{agentName(agent)}</span>
                <span class="count">{at.length}</span>
              </summary>
              <ul>{#each at as index (index)}{@render match(index)}{/each}</ul>
            </details>
          {/if}
        {:else}
          {#if search.query || search.busy}<p class="note">{search.error || (search.busy ? "Searching…" : "No matches")}</p>{/if}
        {/each}
      </div>
    {/if}
  </search>
{/if}

<style>
  search { display: block; background: var(--bg); }
  .bar {
    position: absolute; top: 10px; right: 22px; z-index: 3; width: min(460px, calc(100% - 44px));
    border: 1px solid var(--line); border-radius: 10px; box-shadow: 0 4px 16px rgb(0 0 0 / 14%);
  }
  .side {
    position: relative; flex: none; max-width: 60%; min-height: 0; display: flex; flex-direction: column;
    border-left: 1px solid var(--line); background: var(--panel);
  }
  .edge { position: absolute; z-index: 1; top: 0; bottom: 0; left: -3px; width: 6px; cursor: col-resize; touch-action: none; }
  .edge:hover, .edge.dragging { background: var(--accent); opacity: .4; }
  button { border: 0; border-radius: 6px; padding: 3px 8px; background: transparent; }
  button:hover, summary:hover { background: var(--hover); }
  .line { display: flex; align-items: center; gap: 2px; padding-right: 4px; }
  .line input { flex: 1; min-width: 0; border: 0; outline: none; background: transparent; padding: 8px 10px; }
  .count { color: var(--muted); font-size: var(--smaller); white-space: nowrap; font-variant-numeric: tabular-nums; }
  .line .count { padding: 0 8px; overflow: hidden; text-overflow: ellipsis; }
  .expand { display: inline-flex; padding: 5px 6px; }
  .expand[aria-expanded="true"] { background: var(--soft); }
  .options { display: flex; flex-wrap: wrap; gap: 4px; padding: 0 6px 6px; color: var(--muted); font-size: var(--smaller); }
  .choices { display: flex; flex-wrap: wrap; gap: 4px; }
  .options label { position: relative; padding: 3px 8px; border-radius: 6px; cursor: pointer; }
  .options label:hover { background: var(--hover); }
  .options label:has(input:checked) { background: var(--soft); color: var(--fg); font-weight: 600; }
  .options label:has(input:focus-visible) { outline: 2px solid var(--accent); }
  .options input { position: absolute; inset: 0; margin: 0; opacity: 0; cursor: pointer; }
  .scope { margin-left: auto; }
  .results { flex: 1; min-height: 0; overflow-y: auto; overflow-anchor: none; padding: 4px; border-top: 1px solid var(--line); }
  ul { margin: 0; padding: 0; list-style: none; }
  .match { display: block; width: 100%; padding: 6px 10px; text-align: left; }
  .match[aria-current="true"] { background: var(--soft); }
  .meta { display: flex; gap: 8px; color: var(--muted); font-size: var(--tiny); }
  .kind { font-weight: 600; }
  .kind.user_message { color: var(--accent); }
  time { margin-left: auto; white-space: nowrap; }
  .agent { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  summary {
    position: sticky; top: -4px; display: flex; align-items: center; gap: 6px; padding: 6px 8px; cursor: pointer;
    background: var(--panel); font-size: var(--smaller); font-weight: 600; list-style: none;
  }
  summary::-webkit-details-marker { display: none; }
  summary .count { margin-left: auto; font-weight: normal; }
  .snippet {
    display: -webkit-box; -webkit-box-orient: vertical; line-clamp: 2; -webkit-line-clamp: 2; overflow: hidden;
    font-size: var(--small); line-height: 1.4; overflow-wrap: anywhere;
  }
  mark { background: var(--search-match); color: inherit; border-radius: 2px; }
  .more { width: 100%; color: var(--muted); font-size: var(--smaller); }
  .note { margin: 0; padding: 8px 10px; color: var(--muted); font-size: var(--smaller); }
  :global(::highlight(search)) { background-color: var(--search-match); }
  :global(::highlight(search-current)) { background-color: var(--search-current); color: var(--search-current-fg); }
  @media (max-width: 760px) {
    .side { position: absolute; inset: 0; z-index: 3; width: auto !important; max-width: none; border-left: 0; }
    .edge { display: none; }
  }
</style>
