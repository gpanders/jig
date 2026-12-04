<script lang="ts">
  import { tick } from "svelte";
  import { openSession } from "../stream.ts";
  import { listDirs, projectLabels, sessionProject, sidebar } from "../sidebar/store.svelte.ts";
  import { app } from "../state.svelte.ts";

  interface Choice {
    label: string;
    path: string;
    hint?: string;
    startHere?: boolean;
  }

  let query = $state("");
  let index = $state(0);
  let remote = $state<string[]>([]);
  let loading = $state(false);
  let dialog: HTMLDialogElement;
  let input = $state<HTMLInputElement>();
  let list = $state<HTMLElement>();
  let seq = 0;

  const isPathQuery = $derived(query.trim().startsWith("/") || query.trim().startsWith("~"));

  const known = $derived.by((): Choice[] => {
    const projects: string[] = [];
    const seen = new Set<string>();
    for (const entry of sidebar.list) {
      const project = sessionProject(entry);
      if (project && !seen.has(project)) {
        seen.add(project);
        projects.push(project);
      }
    }
    const labels = projectLabels(projects);
    projects.sort((a, b) => Number(sidebar.pinned.has(b)) - Number(sidebar.pinned.has(a)));
    const items: Choice[] = projects.map((path) => ({
      label: labels.get(path) ?? path,
      path,
      hint: path,
    }));
    for (const entry of sidebar.list) {
      if (entry.cwd && !seen.has(entry.cwd)) {
        seen.add(entry.cwd);
        const slash = entry.cwd.lastIndexOf("/");
        items.push({
          label: slash >= 0 && slash < entry.cwd.length - 1 ? entry.cwd.slice(slash + 1) : entry.cwd,
          path: entry.cwd,
          hint: entry.cwd,
        });
      }
    }
    return items;
  });

  const shown = $derived.by((): Choice[] => {
    const trimmed = query.trim();
    if (!isPathQuery) {
      const words = trimmed.toLowerCase().split(/\s+/).filter(Boolean);
      return words.length === 0
        ? known
        : known.filter((item) => {
            const haystack = `${item.label} ${item.path}`.toLowerCase();
            return words.every((word) => haystack.includes(word));
          });
    }
    const items: Choice[] = [];
    const exact = trimmed.endsWith("/") && trimmed.length > 1 ? trimmed.slice(0, -1) : trimmed;
    if (trimmed === "~" || trimmed.endsWith("/")) {
      items.push({ label: `Start session in ${exact}`, path: exact, startHere: true });
    }
    for (const dir of remote) {
      items.push({ label: dir, path: dir });
    }
    if (items.length === 0 && trimmed.length > 0) {
      items.push({ label: `Start session in ${exact}`, path: exact, startHere: true });
    }
    return items;
  });

  const current = $derived(Math.min(index, Math.max(shown.length - 1, 0)));

  $effect(() => {
    if (!app.dirPickerOpen) return dialog.close();
    app.settingsOpen = false;
    app.paletteOpen = false;
    query = "";
    index = 0;
    remote = [];
    dialog.showModal();
    tick().then(() => input?.focus());
  });

  $effect(() => {
    if (!app.dirPickerOpen || !isPathQuery) {
      remote = [];
      loading = false;
      return;
    }
    const trimmed = query.trim();
    const mySeq = ++seq;
    loading = true;
    listDirs(trimmed).then((dirs) => {
      if (mySeq !== seq) return;
      remote = dirs;
      loading = false;
    });
  });

  $effect(() => {
    list?.children[current]?.scrollIntoView({ block: "nearest" });
  });

  function choose(at: number) {
    const choice = shown[at];
    const target = choice?.path ?? query.trim();
    if (!target) return;
    app.dirPickerOpen = false;
    openSession("new", { cwd: target });
  }

  function complete() {
    const choice = shown[current];
    if (!choice || choice.startHere) return;
    query = choice.path.endsWith("/") ? choice.path : `${choice.path}/`;
    index = 0;
  }

  function keydown(event: KeyboardEvent) {
    if (event.isComposing) return;
    const keys: Record<string, number> = { ArrowDown: 1, ArrowUp: -1 };
    const step = keys[event.key] ?? (event.ctrlKey ? ({ n: 1, p: -1 } as Record<string, number>)[event.key] : undefined);
    if (step) {
      event.preventDefault();
      if (shown.length > 0) index = (current + step + shown.length) % shown.length;
    } else if (event.key === "Tab") {
      event.preventDefault();
      complete();
    } else if (event.key === "Enter") {
      event.preventDefault();
      choose(current);
    }
  }
</script>

<!-- svelte-ignore a11y_click_events_have_key_events, a11y_no_noninteractive_element_interactions -->
<dialog
  bind:this={dialog}
  onclose={() => (app.dirPickerOpen = false)}
  onclick={(event) => event.target === dialog && (app.dirPickerOpen = false)}
>
  {#if app.dirPickerOpen}
    <input
      bind:this={input}
      bind:value={query}
      placeholder="Pick a project or type a directory (e.g. ~/projects/…)"
      autocomplete="off"
      spellcheck="false"
      oninput={() => (index = 0)}
      onkeydown={keydown}
    />
    <div class="list" role="listbox" bind:this={list}>
      {#each shown as item, at (`${item.startHere ? "here:" : ""}${item.path}`)}
        <button
          type="button"
          role="option"
          aria-selected={at === current}
          class:on={at === current}
          onmousemove={() => (index = at)}
          onclick={() => choose(at)}
        >
          <span class:mono={!item.hint}>{item.label}</span>
          {#if item.hint}<span class="hint">{item.hint}</span>{/if}
        </button>
      {:else}
        <div class="empty">{loading ? "Listing directories…" : "Type a path starting with / or ~"}</div>
      {/each}
    </div>
    <div class="foot">Enter to start · Tab to descend into a directory</div>
  {/if}
</dialog>

<style>
  dialog {
    margin: 12vh auto auto; padding: 0; width: min(560px, calc(100vw - 24px));
    background: var(--bg); color: var(--fg); border: 1px solid var(--line); border-radius: 10px;
    box-shadow: 0 12px 32px rgb(0 0 0 / 20%); overflow: hidden;
  }
  dialog[open] { display: flex; flex-direction: column; }
  dialog::backdrop { background: rgb(0 0 0 / 15%); }
  input {
    border: 0; border-bottom: 1px solid var(--line); border-radius: 0; padding: 12px 14px;
    font-size: 1rem; outline: none;
  }
  .list { max-height: 50vh; overflow-y: auto; padding: 4px; }
  button { display: flex; gap: 10px; width: 100%; text-align: left; border: 0; border-radius: 6px; padding: 7px 10px; }
  button.on { background: var(--soft); }
  .mono { font: var(--smaller)/1.4 var(--mono); }
  .hint {
    margin-left: auto; color: var(--muted); font: var(--tiny)/1.4 var(--mono);
    white-space: nowrap; overflow: hidden; text-overflow: ellipsis; max-width: 60%;
  }
  .empty { padding: 7px 10px; color: var(--muted); font-size: var(--smaller); }
  .foot {
    border-top: 1px solid var(--line); padding: 6px 12px;
    color: var(--muted); font-size: var(--tiny);
  }
</style>
