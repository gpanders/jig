<script lang="ts">
  import { tick } from "svelte";
  import { agentNumber, rootId } from "../ids.ts";
  import { agentHint } from "../live.ts";
  import type { Agent, Available } from "$protocol";
  import Sheet from "../Sheet.svelte";
  import { ActionParamFlow, needsParamPrompt, type ParamPromptStep } from "./actionParams.ts";
  import { MAX_FINISHED_AGENTS, partitionPickerAgents } from "../sidebar/agents.ts";
  import {
    archiveSession,
    listSessions,
    projectLabels,
    sessionProject,
    sessionWhen,
    setSortBy,
    sidebar,
    sortChoices,
    sortLabels,
    togglePinSession,
    toggleSortReverse,
    unarchiveSession,
  } from "../sidebar/store.svelte.ts";
  import { app, levels, small } from "../state.svelte.ts";
  import { cancelReload, openSession, reloadAll, showSidebar, unloadSession, view, workspace } from "../stream.ts";

  interface Command {
    label: string;
    hint?: string;
    run?: () => void;
    keepOpen?: boolean;
    /** Opens a second list in place of running. */
    list?: (filtering: boolean) => Command[];
    placeholder?: string;
  }

  let source = $state<(filtering: boolean) => Command[]>(commands);
  let placeholder = $state("Type a command");
  let query = $state("");
  let index = $state(0);
  let paramFlow = $state<ActionParamFlow | null>(null);
  let paramAction = $state<Available | null>(null);
  let paramStep = $state<ParamPromptStep | null>(null);
  let paramPicked = $state<Set<number>>(new Set());
  let paramLoading = $state(false);
  let paramError = $state("");
  let paramSeq = 0;
  let nested = $state(false);
  let keyboard = $state(0);
  let dialog = $state<HTMLDialogElement>();
  let input = $state<HTMLInputElement>();
  let list = $state<HTMLElement>();

  const shown = $derived.by(() => {
    const words = query.toLowerCase().split(/\s+/).filter(Boolean);
    if (paramStep) {
      if (paramStep.kind === "text") return [];
      const items: Array<Command & { optionIndex?: number; isCustom?: boolean }> = [];
      paramStep.options.forEach((opt, optionIndex) => {
        const haystack = `${opt.label} ${opt.detail}`.toLowerCase();
        if (words.every((word) => haystack.includes(word))) {
          items.push({ label: opt.label, hint: opt.detail, optionIndex });
        }
      });
      if (paramStep.custom && query.trim().length > 0) {
        items.push({ label: `Use "${query.trim()}"`, hint: "custom", isCustom: true });
      }
      return items;
    }
    return source(words.length > 0).filter((command) => {
      const haystack = `${command.label} ${command.hint ?? ""}`.toLowerCase();
      return words.every((word) => haystack.includes(word));
    });
  });

  $effect(() => {
    if (!app.paletteOpen) {
      clearParamFlow();
      dialog?.close();
      return;
    }
    app.settingsOpen = false;
    app.dirPickerOpen = false;
    app.sessionInfoOpen = false;
    listSessions();
    dialog?.showModal();
    clearParamFlow();
    showCommands();
  });

  // The on-screen keyboard covers the page instead of resizing it.
  $effect(() => {
    const viewport = window.visualViewport;
    if (!app.paletteOpen || !small.current || !viewport) return;
    const measure = () => (keyboard = Math.max(0, innerHeight - viewport.height - viewport.offsetTop));
    measure();
    viewport.addEventListener("resize", measure);
    return () => viewport.removeEventListener("resize", measure);
  });

  function showCommands() {
    clearParamFlow();
    nested = false;
    showList(commands, "Type a command");
  }

  function submit() {
    if (!paramFlow || !paramStep) return;
    const done = paramStep.kind === "text" ? paramFlow.submitText(query) : paramFlow.submitMultiple([...paramPicked]);
    if (done) void advanceParamFlow();
  }

  function clearParamFlow() {
    paramSeq += 1;
    paramFlow = null;
    paramAction = null;
    paramStep = null;
    paramPicked = new Set();
    paramLoading = false;
    paramError = "";
  }

  async function startActionFlow(action: Available) {
    const pane = workspace.focused;
    if (!pane) return;
    const flow = new ActionParamFlow(action.params ?? [], {}, true);
    paramFlow = flow;
    paramAction = action;
    paramStep = null;
    paramPicked = new Set();
    paramError = "";
    await advanceParamFlow();
  }

  async function advanceParamFlow() {
    const pane = workspace.focused;
    if (!pane || !paramFlow || !paramAction) return;
    const seq = ++paramSeq;
    paramLoading = true;
    paramError = "";
    try {
      const next = await paramFlow.next((param, args) => pane.actionOptions(paramAction!.name, param, args));
      if (seq !== paramSeq) return;
      paramLoading = false;
      if (next.done) {
        const name = paramAction.name;
        const args = next.args;
        clearParamFlow();
        app.paletteOpen = false;
        pane.run(name, args);
        return;
      }
      paramStep = next;
      paramPicked = new Set(next.multiple ? next.selected : []);
      query = next.kind === "text" ? next.value : "";
      placeholder = next.placeholder || (next.kind === "text" ? `Enter ${next.label}` : `Choose ${next.label}`);
      index = !next.multiple && next.selected.length > 0 ? next.selected[0] : 0;
      await tick();
      input?.focus();
    } catch (err) {
      if (seq !== paramSeq) return;
      paramLoading = false;
      paramError = err instanceof Error ? err.message : String(err);
    }
  }

  const current = $derived(Math.min(index, Math.max(shown.length - 1, 0)));

  $effect(() => {
    list?.children[current]?.scrollIntoView({ block: "nearest" });
  });

  function commands(): Command[] {
    const result: Command[] = [];
    const add = (label: string, run: () => void, hint = "") => result.push({ label, run, hint });
    const pick = (label: string, placeholder: string, list: (filtering: boolean) => Command[]) =>
      result.push({ label: `${label}…`, placeholder, list });
    const pane = workspace.focused;
    if (!pane) return result;
    const { feed, agent, connection } = pane;
    const request = connection.request;
    const choices = feed ? levels(connection.models, feed.selection.model) : [];
    if (feed) {
      for (const action of feed.available.values()) {
        if (action.name === "transcribe") {
          if (pane.toggleVoice) add(action.label, () => pane.toggleVoice?.(), action.description);
        } else if (needsParamPrompt(action.params, true)) {
          result.push({
            label: `${action.label}…`,
            hint: action.description,
            keepOpen: true,
            run: () => void startActionFlow(action),
          });
        } else {
          add(action.label, () => pane.run(action.name), action.description);
        }
      }
      for (const tool of feed.transcript.tools.values()) {
        if (tool.state !== "running") continue;
        for (const action of tool.actions) {
          const label = `${action.label} · ${tool.call.name} ${tool.call.summary.text}`;
          add(label, () => pane.runOnCall(action.name, tool.call.id));
        }
      }
    }
    if (connection.surfaces.size > 0) {
      const surfaces = [...connection.surfaces.values()];
      const sid = connection.root || agent;
      pick("Open surface", "Choose a surface", () => surfaces.map((surface) => ({
        label: surface.title || surface.id,
        hint: surface.title && surface.title !== surface.id ? `${surface.id} · v${surface.version}` : `v${surface.version}`,
        run: () => workspace.showSurface(sid, surface.id),
      })));
      pick("Open surface in new tab", "Choose a surface for a new tab", () => surfaces.map((surface) => ({
        label: surface.title || surface.id,
        hint: surface.id,
        run: () => workspace.newSurfaceTab(sid, surface.id),
      })));
    }
    add("New session", () => openSession("new"));
    add("New session in directory…", () => (app.dirPickerOpen = true));
    const known = connection.known(agent);
    if (connection.session) {
      const sid = connection.session.id;
      add("Session info", () => (app.sessionInfoOpen = true));
      if (known) add(agent === connection.root ? "Rename session" : "Rename agent", () => (app.renaming = true));
      if (sidebar.pinnedSessions.has(sid)) add("Unpin session", () => togglePinSession(sid));
      else add("Pin session", () => togglePinSession(sid));
      if (sidebar.archived.has(sid)) add("Unarchive session", () => unarchiveSession(sid));
      else add("Archive session", () => archiveSession(sid));
      const entry = sidebar.list.find((item) => item.id === sid);
      if (entry && !entry.older_core && (sidebar.live[sid] || entry.live)) {
        add("Unload session", () => void unloadSession(sid));
      }
    }
    if (agent !== connection.root) add("Show the main agent", () => view(null));
    if (connection.agents.size > 1) pick("Switch agent", "Choose an agent", (filtering) => agents(view, filtering));
    if (!small.current) {
      add("Split right", () => workspace.split("row"));
      add("Split down", () => workspace.split("column"));
    }
    if (!small.current) add("New tab", () => workspace.newTab());
    if (workspace.panesOf().length > 1) {
      add("Focus next pane", () => workspace.focusNext(1));
      if (!small.current) add(workspace.tab.zoomed ? "Unzoom pane" : "Zoom pane", () => workspace.zoom());
    }
    if (workspace.panes.size > 1) add("Close pane", () => workspace.close());
    if (workspace.layout.tabs.length > 1) {
      add("Next tab", () => workspace.nextTab(1));
      add("Previous tab", () => workspace.nextTab(-1));
      add("Close tab", () => workspace.closeTab());
    }
    const sessions = (inSplit: boolean) => () => {
      const groupBy = app.options.group_by;
      const labels = projectLabels(sidebar.list.map((entry) => sessionProject(entry, groupBy)));
      return sidebar.list.map((entry) => {
        const project = labels.get(sessionProject(entry, groupBy)) ?? "";
        const when = sessionWhen(entry.mtime_ms);
        return {
          label: entry.title || entry.preview || "Untitled",
          hint: project ? `${project} · ${when}` : when,
          run: () => openSession(entry.id, { inSplit }),
        };
      });
    };
    if (sidebar.list.length > 0) {
      pick("Open session", "Open a session", sessions(false));
      if (!small.current) pick("Open session in a split", "Open a session beside this pane", sessions(true));
    }
    if (known && feed && connection.models.length > 1) {
      pick("Switch model", "Choose a model", () => connection.models.map((choice) => ({
        label: choice.name,
        hint: choice.name === feed.selection.model ? "current" : "",
        run: () => request("agent_update", { agent, model: choice.name }),
      })));
    }
    if (known && feed && choices.length > 1) {
      pick("Thinking level", "Choose a thinking level", () => choices.map((level) => ({
        label: level,
        hint: level === feed.selection.level ? "current" : "",
        run: () => request("agent_update", { agent, level }),
      })));
    }
    add(sidebar.open ? "Hide sessions" : "Show sessions", () => showSidebar(!sidebar.open));
    pick("Sort sessions", "Choose session sort order", () => sortChoices.map((choice) => ({
      label: sortLabels[choice],
      hint: choice === sidebar.sortBy ? "current" : "",
      run: () => setSortBy(choice),
    })));
    add("Reverse session sort order", () => toggleSortReverse());
    if (sidebar.archived.size > 0) {
      add(sidebar.showArchived ? "Hide archived sessions" : "Show archived sessions", () => {
        sidebar.showArchived = !sidebar.showArchived;
      });
    }
    add(app.options.timestamps ? "Hide timestamps" : "Show timestamps", () => (app.options.timestamps = !app.options.timestamps));
    add(app.options.cost ? "Hide cost" : "Show cost", () => (app.options.cost = !app.options.cost));
    add("Jump to bottom", () => (pane.pinned = true));
    add("Settings", () => (app.settingsOpen = true));
    if (connection && "waiting" in connection.restartPending) {
      add("Cancel restart", () => cancelReload(connection));
      add("Force restart", () => reloadAll(true, connection));
    } else {
      add("Restart", () => reloadAll(false, connection));
    }
    return result;
  }

  // The agents of the session, active and root first, capping finished children unless filtering.
  function agents(run: (agent: string) => void, filtering = false): Command[] {
    const pane = workspace.focused;
    const connection = pane?.connection;
    if (!pane || !connection) return [];
    const known = [...connection.agents.values()];
    if (known.length === 0) return [{ label: "main", run: () => run(connection.root) }];
    const busy = new Set<string>();
    for (const agent of known) {
      if (connection.hasRunningJobs(agent.id)) busy.add(rootId(agent.id));
    }
    const { active, finished } = partitionPickerAgents(
      known,
      connection.root,
      pane.agent,
      busy,
      (id) => connection.run(id),
    );
    const toCommand = (agent: Agent): Command => {
      const num = agentNumber(agent.id);
      const idTag = num === 0 ? "root" : `#${num}`;
      const baseHint = agentHint(agent, connection.run(agent.id), connection.hasRunningJobs(agent.id));
      return {
        label: agent.title || agent.name,
        hint: `${idTag} · ${baseHint}`,
        run: () => run(rootId(agent.id)),
      };
    };
    const items = active.map(toCommand);
    if (filtering || finished.length <= MAX_FINISHED_AGENTS) {
      for (const agent of finished) items.push(toCommand(agent));
      return items;
    }
    for (const agent of finished.slice(0, MAX_FINISHED_AGENTS)) items.push(toCommand(agent));
    const hidden = finished.length - MAX_FINISHED_AGENTS;
    items.push({
      label: `Show all ${finished.length} finished agents…`,
      hint: `${hidden} more`,
      placeholder: "Filter finished agents",
      list: () => finished.map(toCommand),
    });
    return items;
  }

  async function showList(next: (filtering: boolean) => Command[], text: string) {
    source = next;
    placeholder = text;
    query = "";
    index = 0;
    await tick();
    input?.focus();
  }

  function run(at: number) {
    if (paramStep && paramFlow) {
      if (paramStep.kind === "text") {
        if (paramFlow.submitText(query)) void advanceParamFlow();
        return;
      }
      const item = shown[at] as (Command & { optionIndex?: number; isCustom?: boolean }) | undefined;
      if (!item) {
        if (paramStep.multiple && paramFlow.submitMultiple([...paramPicked])) void advanceParamFlow();
        return;
      }
      if (item.isCustom) {
        if (paramFlow.submitCustom(query)) void advanceParamFlow();
        return;
      }
      if (item.optionIndex !== undefined) {
        if (paramStep.multiple) {
          const next = new Set(paramPicked);
          if (next.has(item.optionIndex)) next.delete(item.optionIndex);
          else next.add(item.optionIndex);
          paramPicked = next;
          return;
        }
        if (paramFlow.submitChoice(item.optionIndex)) void advanceParamFlow();
      }
      return;
    }
    const command = shown[at];
    if (command?.list) {
      nested = true;
      showList(command.list, command.placeholder ?? "");
      return;
    }
    if (command?.keepOpen) {
      command.run?.();
      return;
    }
    app.paletteOpen = false;
    command?.run?.();
  }

  function keydown(event: KeyboardEvent) {
    if (event.isComposing) return;
    if (paramStep?.kind === "text") {
      if (event.key === "Enter") {
        event.preventDefault();
        run(0);
      }
      return;
    }
    if (paramStep?.multiple && event.key === " " && query.length === 0 && shown.length > 0) {
      event.preventDefault();
      run(current);
      return;
    }
    const keys: Record<string, number> = { ArrowDown: 1, ArrowUp: -1 };
    const step = keys[event.key] ?? (event.ctrlKey ? ({ n: 1, p: -1 } as Record<string, number>)[event.key] : undefined);
    if (step) {
      event.preventDefault();
      if (shown.length > 0) index = (current + step + shown.length) % shown.length;
    } else if (event.key === "Enter") {
      event.preventDefault();
      if (paramStep?.multiple && paramFlow) {
        const item = shown[current] as (Command & { isCustom?: boolean }) | undefined;
        if (item?.isCustom) {
          run(current);
          return;
        }
        if (paramPicked.size === 0 && item) run(current);
        if (paramFlow.submitMultiple([...paramPicked])) void advanceParamFlow();
        return;
      }
      run(current);
    }
  }

  function toggle(event: KeyboardEvent) {
    const mod = event.ctrlKey || event.metaKey;
    const key = event.key.toLowerCase();
    if (mod && !event.altKey && ((key === "k" && !event.shiftKey) || (key === "p" && event.shiftKey))) {
      event.preventDefault();
      app.paletteOpen = !app.paletteOpen;
    }
  }
</script>

<svelte:document onkeydown={toggle} />

{#snippet content()}
  {#if app.paletteOpen}
    <div class="top">
      {#if paramStep || paramLoading || paramError}
        <div class="step-head">
          <span class="step-title">{paramStep?.label ?? paramAction?.label ?? ""}</span>
          {#if paramStep?.description}<span class="step-desc">{paramStep.description}</span>{/if}
        </div>
      {/if}
      <div class="search">
        {#if small.current && (nested || paramFlow)}
          <button type="button" class="icon-button" aria-label="Back to commands" onclick={showCommands}>
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="m15 5-7 7 7 7" /></svg>
          </button>
        {/if}
        <input
          bind:this={input}
          bind:value={query}
          {placeholder}
          aria-label={placeholder}
          autocomplete="off"
          spellcheck="false"
          disabled={paramLoading}
          oninput={() => (index = 0)}
          onkeydown={keydown}
        />
        {#if small.current && paramStep && (paramStep.kind === "text" || paramStep.multiple)}
          <button type="button" class="done" onclick={submit}>Done</button>
        {/if}
      </div>
    </div>
    {#if paramLoading}
      <div class="empty">Loading options…</div>
    {:else if paramError}
      <div class="empty">{paramError}</div>
    {:else if paramStep?.kind === "text"}
      {#if !small.current}
        <div class="empty">Press Enter to submit{paramStep.param.required ? "" : " (optional)"}</div>
      {/if}
    {:else}
      <div class="list" role="listbox" bind:this={list}>
        {#each shown as command, at (at)}
          {@const optIdx = (command as { optionIndex?: number }).optionIndex}
          {@const checked = paramStep?.multiple && optIdx !== undefined && paramPicked.has(optIdx)}
          <button
            type="button"
            role="option"
            aria-selected={at === current}
            class:on={at === current && (!small.current || query.length > 0)}
            onmousemove={() => (index = at)}
            onclick={() => run(at)}
          >
            <span>{paramStep?.multiple ? (checked ? "☑ " : "☐ ") : ""}{command.label}</span>
            {#if command.hint}<span class="hint">{command.hint}</span>{/if}
          </button>
        {:else}
          <div class="empty">{paramStep ? "No matching options" : "No matching commands"}</div>
        {/each}
      </div>
    {/if}
  {/if}
{/snippet}

{#if small.current}
  <Sheet tall open={app.paletteOpen} label="Commands" close={() => (app.paletteOpen = false)}>
    <div class="sheet-body" style:padding-bottom={`${keyboard}px`}>{@render content()}</div>
  </Sheet>
{:else}
  <!-- svelte-ignore a11y_click_events_have_key_events, a11y_no_noninteractive_element_interactions -->
  <dialog
    bind:this={dialog}
    onclose={() => {
      if (!dialog?.open) app.paletteOpen = false;
    }}
    onclick={(event) => event.target === dialog && (app.paletteOpen = false)}
  >
    {@render content()}
  </dialog>
{/if}

<style>
  dialog {
    margin: 12vh auto auto; padding: 0; width: min(560px, calc(100vw - 24px));
    background: var(--bg); color: var(--fg); border: 1px solid var(--line); border-radius: 10px;
    box-shadow: 0 12px 32px rgb(0 0 0 / 20%); overflow: hidden;
  }
  dialog[open] { display: flex; flex-direction: column; }
  dialog::backdrop { background: rgb(0 0 0 / 15%); }
  .search { display: flex; align-items: center; border-bottom: 1px solid var(--line); }
  input {
    flex: 1; min-width: 0; border: 0; border-radius: 0; padding: 12px 14px; font-size: 1.0625rem; outline: none;
    background: transparent;
  }
  .step-head {
    display: flex; flex-direction: column; gap: 2px; padding: 10px 14px 0;
  }
  .step-title { font-weight: 600; font-size: var(--smaller); }
  .step-desc { color: var(--muted); font-size: var(--smaller); }
  .list { max-height: 50vh; overflow-y: auto; padding: 4px; }
  .list button { display: flex; gap: 10px; width: 100%; text-align: left; border: 0; border-radius: 6px; padding: 7px 10px; }
  .list button.on { background: var(--soft); }
  .hint { margin-left: auto; color: var(--muted); font-size: var(--smaller); white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .empty { padding: 7px 10px; color: var(--muted); }
  @media (max-width: 760px) {
    .sheet-body { min-height: 88dvh; }
    .top { position: sticky; top: 28px; z-index: 1; padding-bottom: 8px; background: var(--bg); }
    .step-head { padding: 0 4px 10px; }
    .search { gap: 4px; padding: 0 4px; border: 0; border-radius: 12px; background: var(--soft); }
    .search button { flex-shrink: 0; min-width: 44px; height: 44px; border: 0; background: transparent; }
    .search svg { width: 20px; height: 20px; }
    .done { color: var(--accent); font-weight: 600; }
    input { padding: 11px 10px; }
    .list { max-height: none; overflow: visible; padding: 0; }
    .list button {
      flex-direction: column; justify-content: center; gap: 2px; min-height: 52px; padding: 8px 4px;
      border-bottom: 1px solid var(--line); border-radius: 0;
    }
    .list button:last-child { border-bottom: 0; }
    .hint { max-width: 100%; margin: 0; }
    .empty { padding: 12px 4px; }
  }
</style>
