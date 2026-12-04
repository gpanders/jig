<script lang="ts">
  import { tick } from "svelte";
  import { openSession, reloadAll, showSidebar, view } from "../connection.ts";
  import { request } from "../rpc.ts";
  import { sessionWhen, sidebar } from "../sidebar/store.svelte.ts";
  import { app, levels, viewed } from "../state.svelte.ts";
  import * as transcript from "../transcript/transcript.ts";

  interface Command {
    label: string;
    hint?: string;
    run?: () => void;
    /** Opens a second list in place of running. */
    list?: () => Command[];
    placeholder?: string;
  }

  let source = $state<() => Command[]>(commands);
  let placeholder = $state("Type a command");
  let query = $state("");
  let index = $state(0);
  let input = $state<HTMLInputElement>();
  let list = $state<HTMLElement>();

  const shown = $derived.by(() => {
    const words = query.toLowerCase().split(/\s+/).filter(Boolean);
    return source().filter((command) => words.every((word) => command.label.toLowerCase().includes(word)));
  });

  $effect(() => {
    if (!app.paletteOpen) return;
    app.settingsOpen = false;
    showList(commands, "Type a command");
  });

  const current = $derived(Math.min(index, Math.max(shown.length - 1, 0)));

  $effect(() => {
    list?.children[current]?.scrollIntoView({ block: "nearest" });
  });

  function commands(): Command[] {
    const result: Command[] = [];
    const add = (label: string, run: () => void, hint = "") => result.push({ label, run, hint });
    const pick = (label: string, placeholder: string, list: () => Command[]) =>
      result.push({ label: `${label}…`, placeholder, list });
    for (const action of app.available.values()) {
      add(action.label, () => request("run_action", { agent: viewed(), name: action.name }), action.description);
    }
    add("New session", () => openSession("new"));
    if (app.session) add("Rename session", () => (app.renaming = true));
    if (app.viewing) add("Show the main agent", () => view(null));
    const others = sidebar.list.filter((entry) => entry.id !== app.session?.id);
    if (others.length > 0) {
      pick("Open session", "Open a session", () => others.map((entry) => ({
        label: entry.title || entry.preview || "Untitled",
        hint: sessionWhen(entry.mtime_ms),
        run: () => openSession(entry.id),
      })));
    }
    if (app.models.length > 1) {
      pick("Switch model", "Choose a model", () => app.models.map((choice) => ({
        label: choice.name,
        hint: choice.name === app.selection.model ? "current" : "",
        run: () => request("set_model", { agent: viewed(), model: choice.name }),
      })));
    }
    if (levels().length > 1) {
      pick("Thinking level", "Choose a thinking level", () => levels().map((level) => ({
        label: level,
        hint: level === app.selection.level ? "current" : "",
        run: () => request("set_thinking", { agent: viewed(), level }),
      })));
    }
    add(sidebar.open ? "Hide sessions" : "Show sessions", () => showSidebar(!sidebar.open));
    add(app.options.timestamps ? "Hide timestamps" : "Show timestamps", () => (app.options.timestamps = !app.options.timestamps));
    add("Jump to bottom", () => transcript.jumpToBottom());
    add("Settings", () => (app.settingsOpen = true));
    add("Reload", () => reloadAll());
    return result;
  }

  async function showList(next: () => Command[], text: string) {
    source = next;
    placeholder = text;
    query = "";
    index = 0;
    await tick();
    input?.focus();
  }

  function close() {
    app.paletteOpen = false;
    document.getElementById("prompt")?.focus();
  }

  function run(at: number) {
    const command = shown[at];
    if (command?.list) {
      showList(command.list, command.placeholder ?? "");
      return;
    }
    close();
    command?.run?.();
  }

  function keydown(event: KeyboardEvent) {
    if (event.isComposing) return;
    const keys: Record<string, number> = { ArrowDown: 1, ArrowUp: -1 };
    const step = keys[event.key] ?? (event.ctrlKey ? ({ n: 1, p: -1 } as Record<string, number>)[event.key] : undefined);
    if (step) {
      event.preventDefault();
      if (shown.length > 0) index = (current + step + shown.length) % shown.length;
    } else if (event.key === "Enter") {
      event.preventDefault();
      run(current);
    } else if (event.key === "Escape") {
      event.preventDefault();
      close();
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

{#if app.paletteOpen}
  <!-- svelte-ignore a11y_click_events_have_key_events, a11y_no_static_element_interactions -->
  <div id="palette" onclick={(event) => event.target === event.currentTarget && (app.paletteOpen = false)}>
    <div class="panel">
      <input
        id="palette-input"
        bind:this={input}
        bind:value={query}
        {placeholder}
        autocomplete="off"
        spellcheck="false"
        oninput={() => (index = 0)}
        onkeydown={keydown}
      />
      <div id="palette-list" role="listbox" bind:this={list}>
        {#each shown as command, at (at)}
          <button
            type="button"
            role="option"
            aria-selected={at === current}
            class:on={at === current}
            onmousemove={() => (index = at)}
            onclick={(event) => {
              event.stopPropagation();
              run(at);
            }}
          >
            <span>{command.label}</span>
            {#if command.hint}<span class="hint">{command.hint}</span>{/if}
          </button>
        {:else}
          <div class="empty">No matching commands</div>
        {/each}
      </div>
    </div>
  </div>
{/if}
