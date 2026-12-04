<script lang="ts">
  import { request } from "../rpc.ts";
  import { showSidebar, view } from "../connection.ts";
  import { app, viewed, viewedTitle } from "../state.svelte.ts";

  const title = $derived(viewedTitle());
  let input = $state<HTMLInputElement>();

  $effect(() => {
    const cwd = app.session?.cwd ?? "";
    const label = title || cwd.replace(/\/+$/, "").split("/").pop() || cwd;
    document.title = label ? `${label} · jig` : "jig";
  });

  $effect(() => {
    if (!app.renaming || !input) return;
    input.value = title;
    input.focus();
    input.select();
  });

  function rename() {
    if (app.session) app.renaming = true;
  }

  function keydown(event: KeyboardEvent) {
    if (event.key === "Escape") {
      event.preventDefault();
      app.renaming = false;
    } else if (event.key === "Enter" && !event.isComposing) {
      event.preventDefault();
      const next = input!.value.trim();
      app.renaming = false;
      request("set_title", { agent: viewed(), title: next });
    }
  }
</script>

<header>
  <button
    id="show-sidebar"
    class="icon-button"
    title="Show sessions"
    aria-label="Show sessions"
    onclick={(event) => {
      event.stopPropagation();
      showSidebar(true);
    }}
  >
    <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><rect x="3" y="4" width="18" height="16" rx="2" /><path d="M9 4v16" /></svg>
  </button>
  {#if app.viewing}
    <button id="crumb" title="Show the main agent" onclick={() => view(null)}>{app.sessionTitle || "Untitled"}</button>
  {/if}
  {#if app.renaming}
    <input id="title-input" bind:this={input} placeholder="Session title (empty clears)" onkeydown={keydown} onblur={() => (app.renaming = false)} />
  {:else}
    <button
      id="title"
      class:untitled={!title}
      title={app.session?.id ? `Rename session ${app.session.id}` : "Rename session"}
      onclick={rename}>{title || "Untitled"}</button
    >
  {/if}
  <span class="grow"></span>
  <button
    id="palette-button"
    class="icon-button"
    title="Commands (Ctrl+K)"
    aria-label="Commands"
    onclick={(event) => {
      event.stopPropagation();
      app.paletteOpen = true;
    }}
  >
    <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><path d="m5 7 5 5-5 5M12 17h7" /></svg>
  </button>
  <button
    id="settings-button"
    class="icon-button"
    title="Settings"
    aria-label="Settings"
    onclick={(event) => {
      event.stopPropagation();
      app.settingsOpen = !app.settingsOpen;
    }}
  >
    <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><circle cx="12" cy="12" r="3" /><path d="M19.4 15a1.7 1.7 0 0 0 .3 1.8l.1.1a2 2 0 1 1-2.8 2.8l-.1-.1a1.7 1.7 0 0 0-1.8-.3 1.7 1.7 0 0 0-1 1.5V21a2 2 0 1 1-4 0v-.1a1.7 1.7 0 0 0-1.1-1.5 1.7 1.7 0 0 0-1.8.3l-.1.1a2 2 0 1 1-2.8-2.8l.1-.1a1.7 1.7 0 0 0 .3-1.8 1.7 1.7 0 0 0-1.5-1H3a2 2 0 1 1 0-4h.1a1.7 1.7 0 0 0 1.5-1.1 1.7 1.7 0 0 0-.3-1.8l-.1-.1a2 2 0 1 1 2.8-2.8l.1.1a1.7 1.7 0 0 0 1.8.3H9a1.7 1.7 0 0 0 1-1.5V3a2 2 0 1 1 4 0v.1a1.7 1.7 0 0 0 1 1.5 1.7 1.7 0 0 0 1.8-.3l.1-.1a2 2 0 1 1 2.8 2.8l-.1.1a1.7 1.7 0 0 0-.3 1.8V9a1.7 1.7 0 0 0 1.5 1H21a2 2 0 1 1 0 4h-.1a1.7 1.7 0 0 0-1.5 1z" /></svg>
  </button>
</header>
