<script lang="ts">
  import { request } from "../rpc.ts";
  import { app, levels, viewed, viewedAgent } from "../state.svelte.ts";
  import type { Level } from "../protocol.ts";
  import type { Attachment } from "../state.svelte.ts";
  import * as transcript from "../transcript/transcript.ts";
  import Picker from "./Picker.svelte";
  import { imageFiles, upload } from "./upload.ts";

  let prompt = $state<HTMLTextAreaElement>();
  let composer = $state<HTMLElement>();
  let files = $state<HTMLInputElement>();
  let dropping = $state(false);
  let nextAttachment = 1;

  // An on-screen keyboard has no Shift+Enter, so Enter adds a line and the button sends.
  const touch = matchMedia("(pointer: coarse)");

  const stop = $derived(app.running && !app.prompt.trim() && app.attachments.length === 0);
  const placeholder = $derived(!app.viewing || viewedAgent() ? "Message jig" : "This agent ended");

  const cost = $derived.by(() => {
    if (!app.usage) return "";
    const { usd, unpriced } = app.usage.cost;
    return usd || unpriced ? `$${usd.toFixed(2)}${unpriced ? "+" : ""}` : "";
  });

  const context = $derived.by(() => {
    const usage = app.usage;
    if (!usage?.context_window) return null;
    const percent = Math.min(100, Math.round((100 * usage.context_tokens) / usage.context_window));
    const k = (n: number) => `${Math.round(n / 1000)}k`;
    return { percent, title: `Context: ${percent}% (${k(usage.context_tokens)} of ${k(usage.context_window)} tokens)` };
  });

  $effect(() => {
    void app.prompt;
    if (!prompt) return;
    prompt.style.height = "auto";
    prompt.style.height = `${prompt.scrollHeight}px`;
  });

  function attach(given: File[]) {
    for (const file of given) {
      const entry: Attachment = {
        id: nextAttachment++,
        name: file.name || "image.png",
        previewUrl: URL.createObjectURL(file),
        path: "",
        error: "",
        uploading: true,
        done: Promise.resolve(),
      };
      app.attachments.push(entry);
      const shown = app.attachments[app.attachments.length - 1];
      shown.done = upload(file).then(
        (path) => void (shown.path = path),
        (error: Error) => void (shown.error = error.message || "upload failed"),
      ).finally(() => (shown.uploading = false));
    }
  }

  function remove(id: number) {
    const index = app.attachments.findIndex((item) => item.id === id);
    if (index < 0) return;
    URL.revokeObjectURL(app.attachments[index].previewUrl);
    app.attachments.splice(index, 1);
  }

  function clearAttachments() {
    for (const item of app.attachments) URL.revokeObjectURL(item.previewUrl);
    app.attachments = [];
  }

  async function send(interrupt: boolean) {
    await Promise.all(app.attachments.map((item) => item.done));
    const failed = app.attachments.find((item) => item.error);
    if (failed) {
      transcript.note("err", `image upload failed: ${failed.error}`);
      return;
    }
    const text = app.prompt;
    const paths = app.attachments.map((item) => item.path).filter(Boolean);
    if (!text.trim() && paths.length === 0) {
      if (interrupt && app.queued.length > 0) request("run_action", { agent: viewed(), name: "send_now" });
      return;
    }
    const combined = paths.length === 0 ? text : text.trim() ? `${paths.join("\n")}\n\n${text}` : paths.join("\n");
    request("submit", interrupt ? { agent: viewed(), text: combined, interrupt } : { agent: viewed(), text: combined });
    app.prompt = "";
    clearAttachments();
  }

  function keydown(event: KeyboardEvent) {
    if (event.key !== "Enter" || event.shiftKey || event.isComposing) return;
    if (touch.matches && !event.altKey) return;
    event.preventDefault();
    send(event.altKey);
  }

  function paste(event: ClipboardEvent) {
    const given = imageFiles(event.clipboardData);
    if (given.length === 0) return;
    event.preventDefault();
    attach(given);
  }

  function pasteAnywhere(event: ClipboardEvent) {
    const target = event.target as HTMLElement | null;
    if (target === prompt || target?.tagName === "INPUT" || target?.tagName === "TEXTAREA") return;
    paste(event);
  }

  function drop(event: DragEvent) {
    dropping = false;
    const given = imageFiles(event.dataTransfer);
    if (given.length === 0) return;
    event.preventDefault();
    attach(given);
  }

  function hasFiles(event: DragEvent) {
    return event.dataTransfer?.types?.includes("Files") ?? false;
  }

  function sendOrStop() {
    if (stop) request("interrupt", viewed());
    else send(false);
    prompt?.focus();
  }
</script>

<svelte:document
  onpaste={pasteAnywhere}
  ondragover={(event) => hasFiles(event) && event.preventDefault()}
  ondrop={(event) => !composer?.contains(event.target as Node) && drop(event)}
/>

<div id="attachments">
  {#each app.attachments as item (item.id)}
    <div class="attachment" class:uploading={item.uploading} class:failed={item.error}>
      {#if item.previewUrl}<img src={item.previewUrl} alt={item.name} />{/if}
      <span class="label">{item.error || (item.uploading ? `Uploading ${item.name}…` : item.name)}</span>
      <button class="remove" type="button" title="Remove image" aria-label={`Remove ${item.name}`} onclick={() => remove(item.id)}>×</button>
    </div>
  {/each}
</div>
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
    id="image-input"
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
  <button id="attach" class="icon-button" type="button" title="Attach image" aria-label="Attach image" onclick={() => files?.click()}>
    <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="5" width="18" height="14" rx="2" /><circle cx="8.5" cy="10" r="1.5" /><path d="m21 15-5-5L5 19" /></svg>
  </button>
  <textarea id="prompt" rows="1" {placeholder} bind:this={prompt} bind:value={app.prompt} onkeydown={keydown} onpaste={paste}></textarea>
  <button
    id="send"
    title={stop ? "Stop the current turn" : app.running ? "Queue (Enter) or interrupt (Alt+Enter)" : "Send (Enter)"}
    onclick={sendOrStop}
  >
    {#if stop}
      <svg viewBox="0 0 12 12"><rect x="2" y="2" width="8" height="8" rx="1" fill="currentColor" /></svg>
    {:else}
      <svg viewBox="0 0 12 12" fill="none" stroke="currentColor" stroke-width="1.8"><path d="M6 10V2M2.5 5.5 6 2l3.5 3.5" /></svg>
    {/if}
  </button>
</div>
<div class="composer-meta">
  <Picker
    id="model"
    title="Model"
    label={app.selection.model.split("/").pop() ?? ""}
    values={app.models.map((choice) => choice.name)}
    value={app.selection.model}
    choose={(model) => request("set_model", { agent: viewed(), model })}
  />
  {#if levels().length > 0}
    <Picker
      id="level"
      title="Thinking level"
      label={app.selection.level ?? ""}
      values={levels()}
      value={app.selection.level ?? ""}
      choose={(level) => request("set_thinking", { agent: viewed(), level: level as Level })}
    />
  {/if}
  <span id="cost">{cost}</span>
  {#if context}
    <svg id="context" class:full={context.percent >= 80} viewBox="0 0 20 20">
      <title>{context.title}</title>
      <circle cx="10" cy="10" r="7" />
      <circle id="context-used" cx="10" cy="10" r="7" pathLength="100" stroke-dasharray={`${context.percent} 100`} />
    </svg>
  {/if}
  {#if app.available.has("compact")}
    <button id="compact" class="icon-button" title="Compact the conversation" onclick={() => request("run_action", { agent: viewed(), name: "compact" })}>
      <svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M10 2v5M7 4.5l3 3 3-3M10 18v-5M7 15.5l3-3 3 3M4 10h12" /></svg>
    </button>
  {/if}
</div>
