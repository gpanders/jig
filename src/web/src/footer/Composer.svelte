<script lang="ts">
  import { usePane } from "../context.ts";
  import type { Level } from "../protocol.ts";
  import { app, levels, shortPath } from "../state.svelte.ts";
  import { workspace } from "../stream.ts";
  import Picker from "./Picker.svelte";
  import { encode, imageFiles } from "./image.ts";

  const pane = usePane();
  const feed = $derived(pane.feed);
  const connection = $derived(pane.connection);
  const request = $derived(connection.request);
  const choices = $derived(levels(connection.models, feed.selection.model));

  let prompt = $state<HTMLTextAreaElement>();
  let composer = $state<HTMLElement>();
  let files = $state<HTMLInputElement>();
  let dropping = $state(false);
  let shiftHeld = $state(false);

  // An on-screen keyboard has no Shift+Enter, so Enter adds a line and the button sends.
  const touch = matchMedia("(pointer: coarse)");

  const stop = $derived(feed.running && !pane.prompt.trim() && pane.attachments.length === 0);
  const stopTitle = $derived(shiftHeld ? "Stop and end all jobs" : "Stop");
  const placeholder = "Message jig";

  const cwd = $derived(connection.agents.get(pane.agent)?.cwd || connection.session?.cwd || "");
  const displayCwd = $derived(cwd ? shortPath(cwd) : "");

  const cost = $derived.by(() => {
    if (!feed.usage) return "";
    const { usd, unpriced } = feed.usage.cost;
    return usd || unpriced ? `$${usd.toFixed(2)}${unpriced ? "+" : ""}` : "";
  });

  const context = $derived.by(() => {
    const usage = feed.usage;
    if (!usage?.context_window) return null;
    const percent = Math.min(100, Math.round((100 * usage.context_tokens) / usage.context_window));
    const k = (n: number) => `${Math.round(n / 1000)}k`;
    return { percent, title: `Context: ${percent}% (${k(usage.context_tokens)} of ${k(usage.context_window)} tokens)` };
  });

  $effect(() => {
    void pane.prompt;
    if (!prompt) return;
    prompt.style.height = "auto";
    prompt.style.height = `${prompt.scrollHeight}px`;
  });

  function attach(given: File[]) {
    for (const file of given) pane.attach(file, encode);
  }

  function keydown(event: KeyboardEvent) {
    if (event.key !== "Enter" || event.shiftKey || event.isComposing) return;
    if (touch.matches && !event.altKey) return;
    event.preventDefault();
    pane.submit(event.altKey);
  }

  function paste(event: ClipboardEvent) {
    const given = imageFiles(event.clipboardData);
    if (given.length === 0) return;
    event.preventDefault();
    attach(given);
  }

  // A paste outside any text field goes to the focused pane.
  function pasteAnywhere(event: ClipboardEvent) {
    if (workspace.focused !== pane) return;
    const target = event.target as HTMLElement | null;
    if (target === prompt || target?.tagName === "INPUT" || target?.tagName === "TEXTAREA") return;
    paste(event);
  }

  function drop(event: DragEvent) {
    dropping = false;
    const given = imageFiles(event.dataTransfer);
    if (given.length === 0) return;
    event.preventDefault();
    event.stopPropagation();
    attach(given);
  }

  function hasFiles(event: DragEvent) {
    return event.dataTransfer?.types?.includes("Files") ?? false;
  }

  function sendOrStop(event: MouseEvent) {
    if (stop) {
      if (event.shiftKey) pane.run("stop");
      else request("interrupt", pane.agent);
    } else {
      pane.submit(false);
    }
    prompt?.focus();
  }
</script>

<svelte:window
  onkeydown={(event) => {
    if (event.key === "Shift") shiftHeld = true;
  }}
  onkeyup={(event) => {
    if (event.key === "Shift") shiftHeld = false;
  }}
  onblur={() => (shiftHeld = false)}
/>

<svelte:document
  onpaste={pasteAnywhere}
  ondragover={(event) => hasFiles(event) && event.preventDefault()}
  ondrop={(event) => workspace.focused === pane && !composer?.contains(event.target as Node) && drop(event)}
/>

{#if pane.attachments.length > 0}
  <div class="attachments">
    {#each pane.attachments as item (item.id)}
      <div class="attachment" class:encoding={item.encoding} class:failed={item.error}>
        {#if item.previewUrl}<img src={item.previewUrl} alt={item.name} />{/if}
        <span class="label">{item.error || (item.encoding ? `Reading ${item.name}…` : item.name)}</span>
        <button class="remove" type="button" title="Remove image" aria-label={`Remove ${item.name}`} onclick={() => pane.removeAttachment(item.id)}>×</button>
      </div>
    {/each}
  </div>
{/if}
<div
  class="composer"
  class:drop={dropping}
  role="group"
  bind:this={composer}
  ondragover={(event) => {
    if (!hasFiles(event)) return;
    event.preventDefault();
    dropping = true;
  }}
  ondragleave={() => (dropping = false)}
  ondrop={drop}
>
  <input
    type="file"
    accept="image/*"
    multiple
    hidden
    bind:this={files}
    onchange={() => {
      const given = [...(files!.files ?? [])];
      if (given.length > 0) attach(given);
      files!.value = "";
    }}
  />
  <button class="icon-button attach" type="button" title="Attach image" aria-label="Attach image" onclick={() => files?.click()}>
    <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="5" width="18" height="14" rx="2" /><circle cx="8.5" cy="10" r="1.5" /><path d="m21 15-5-5L5 19" /></svg>
  </button>
  <textarea rows="1" {placeholder} bind:this={prompt} bind:value={pane.prompt} onkeydown={keydown} onpaste={paste}></textarea>
  <button
    class="icon-button send"
    type="button"
    title={stop ? stopTitle : feed.running ? "Queue (Enter) or interrupt (Alt+Enter)" : "Send (Enter)"}
    aria-label={stop ? stopTitle : "Send"}
    onclick={sendOrStop}
  >
    {#if stop}
      <svg viewBox="0 0 24 24"><rect x="4.5" y="4.5" width="15" height="15" rx="2.5" fill="currentColor" /></svg>
    {:else}
      <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"
        ><path d="M12 19V5M6 11l6-6 6 6" /></svg
      >
    {/if}
  </button>
</div>
<div class="meta">
  {#if cwd}
    <span class="cwd" title={cwd}>{displayCwd}</span>
  {/if}
  <div class="meta-right">
    {#if connection.known(pane.agent)}
      <Picker
        title="Model"
        label={feed.selection.model.split("/").pop() ?? ""}
        values={connection.models.map((choice) => choice.name)}
        value={feed.selection.model}
        choose={(model) => request("agent_update", { agent: pane.agent, model })}
      />
      {#if choices.length > 0}
        <Picker
          secondary
          title="Thinking level"
          label={feed.selection.level ?? ""}
          values={choices}
          value={feed.selection.level ?? ""}
          choose={(level) => request("agent_update", { agent: pane.agent, level: level as Level })}
        />
      {/if}
    {:else if feed.selection.model}
      <span class="cost">{feed.selection.model.split("/").pop() ?? ""}</span>
    {/if}
    {#if app.options.cost && cost}
      <span class="cost">{cost}</span>
    {/if}
    {#if context}
      <svg class="context" class:full={context.percent >= 80} viewBox="0 0 20 20">
        <title>{context.title}</title>
        <circle cx="10" cy="10" r="7" />
        <circle class="used" cx="10" cy="10" r="7" pathLength="100" stroke-dasharray={`${context.percent} 100`} />
      </svg>
    {/if}
    {#if feed.available.has("compact")}
      <button class="icon-button" title="Compact the conversation" onclick={() => pane.run("compact")}>
        <svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M10 2v5M7 4.5l3 3 3-3M10 18v-5M7 15.5l3-3 3 3M4 10h12" /></svg>
      </button>
    {/if}
  </div>
</div>

<style>
  .attachments { display: flex; flex-wrap: wrap; gap: 8px; }
  .attachment {
    position: relative; display: flex; align-items: center; gap: 8px;
    border: 1px solid var(--line); background: var(--soft); border-radius: 8px;
    padding: 4px 26px 4px 4px; max-width: 220px; font-size: var(--smaller);
  }
  .attachment.encoding { opacity: .65; }
  .attachment.failed { border-color: var(--error); color: var(--error); }
  .attachment img { width: 40px; height: 40px; object-fit: cover; border-radius: 5px; display: block; flex-shrink: 0; }
  .label { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; color: var(--muted); }
  .failed .label { color: var(--error); }
  .remove {
    position: absolute; top: 2px; right: 2px; width: 20px; height: 20px; padding: 0; border: 0;
    border-radius: 50%; display: flex; align-items: center; justify-content: center;
    color: var(--muted); font-size: var(--font); line-height: 1;
  }
  .remove:hover { background: var(--hover); color: var(--fg); }
  .composer {
    display: flex; align-items: flex-end; gap: 8px; border: 1px solid var(--line); border-radius: 14px;
    padding: 8px 8px 8px 10px; background: var(--bg);
  }
  .composer:focus-within { border-color: var(--faint); }
  .composer.drop { border-color: var(--accent); background: var(--soft); }
  :global([data-theme="warm"]) .composer { border-radius: 10px; box-shadow: 0 2px 10px rgb(0 0 0 / 5%); }
  .attach, .send { width: 30px; height: 30px; display: flex; align-items: center; justify-content: center; flex-shrink: 0; }
  textarea {
    flex: 1; border: 0; outline: 0; resize: none; background: transparent; padding: 4px 0;
    min-height: 1.6em; max-height: 40vh; line-height: 1.5;
  }
  .send { color: var(--fg); padding: 0; }
  @media (pointer: coarse) {
    .attach, .send { width: 36px; height: 36px; }
  }
  .meta {
    display: flex; align-items: center; gap: 10px;
    padding: 6px 4px 0; font-size: var(--smaller); color: var(--muted);
  }
  .cwd {
    flex: 1; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap;
  }
  .meta-right {
    display: flex; align-items: center; gap: 10px; flex-shrink: 0; margin-left: auto;
  }
  .cost { font-variant-numeric: tabular-nums; }
  .context { width: 16px; height: 16px; transform: rotate(-90deg); fill: none; stroke-width: 2.6; }
  .context circle { stroke: var(--line); }
  .context .used { stroke: var(--accent); stroke-linecap: round; }
  .context.full .used { stroke: var(--warning); }
  .meta :global(svg) { width: 15px; height: 15px; }
</style>
