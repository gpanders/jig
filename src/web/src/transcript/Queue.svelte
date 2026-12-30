<script lang="ts">
  import { usePane } from "../context.ts";
  import { formatDuration } from "../footer/voice.ts";
  import { imagesOf } from "./model.svelte.ts";
  import Scan from "./Scan.svelte";
  import UserPrompt from "./UserPrompt.svelte";

  const pane = usePane();
  const feed = $derived(pane.feed);
  const recall = $derived(feed.queued.length > 0 && feed.available.has("recall"));
  const sendNow = $derived(feed.queued.length > 0 && feed.available.has("send_now"));
</script>

{#if feed.queued.length > 0}
  {#each feed.queued as entry (entry.ref)}
    {#if entry.method === "post"}
      {@const { name, from_agent: from, origin, text } = entry.params}
      <div class="post">{name || from || origin}: {text}</div>
    {:else}
      <UserPrompt
        text={entry.params.text ?? ""}
        images={imagesOf(entry.params.payloads)}
        occurrences={entry.params.occurrences}
        payloads={entry.params.payloads}
        queued
      />
    {/if}
  {/each}
  {#if recall || sendNow}
    <div class="actions">
      {#if recall}
        <button
          class="icon-button"
          title="Move the queued prompts back to the message box"
          onclick={() => pane.run("recall")}
        >
          <svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linejoin="round"><path d="M4 16l1-4 8.5-8.5 3 3L8 15z" /></svg>
        </button>
      {/if}
      {#if sendNow}
        <button
          class="link"
          title="Interrupt the current step and send the queued prompts (Alt+Enter)"
          onclick={() => pane.run("send_now")}>Send now</button
        >
      {/if}
    </div>
  {/if}
{/if}

{#each pane.transcribing as prompt (prompt.id)}
  <div class="transcribing">
    <UserPrompt text={prompt.text} images={prompt.attachments.flatMap((item) => item.image ?? [])} queued={prompt.failed}>
      <span class="voice">
        {#if prompt.failed}
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="9" y="3" width="6" height="12" rx="3" /><path d="M5 10a7 7 0 0 0 14 0M12 19v3M8 22h8" /></svg>
          {prompt.recording?.problem}
        {:else}
          <Scan levels={prompt.recording?.levels ?? []} />
        {/if}
        {formatDuration(prompt.recording?.seconds ?? 0)}
      </span>
    </UserPrompt>
  </div>
{/each}

<style>
  .post { opacity: .55; color: var(--muted); font-size: var(--small); overflow-wrap: anywhere; }
  .transcribing { display: contents; }
  .voice { display: flex; align-items: center; gap: 6px; font-variant-numeric: tabular-nums; }
  .voice svg { width: 16px; height: 16px; flex-shrink: 0; }
  .actions { align-self: flex-end; display: flex; gap: 4px; align-items: center; margin-top: -10px; }
  .link { border: 0; padding: 2px 4px; font-size: var(--smaller); color: var(--muted); }
  .link:hover { background: transparent; color: var(--fg); text-decoration: underline; }
  @media (pointer: coarse) {
    .link { padding: 6px 8px; font-size: var(--small); }
  }
</style>
