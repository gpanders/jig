<script lang="ts">
  import { usePane } from "../context.ts";
  import UserPrompt from "./UserPrompt.svelte";

  const pane = usePane();
  const feed = $derived(pane.feed);
  const recall = $derived(feed.queued.length > 0 && feed.available.has("recall"));
  const sendNow = $derived(feed.queued.length > 0 && feed.available.has("send_now"));
</script>

{#if feed.queued.length > 0}
  {#each feed.queued as prompt (prompt.id)}
    <UserPrompt text={prompt.text} images={prompt.images ?? []} from={prompt.from} queued />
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
          title="Interrupt the current turn and send the queued prompts (Alt+Enter)"
          onclick={() => pane.run("send_now")}>Send now</button
        >
      {/if}
    </div>
  {/if}
{/if}

<style>
  .actions { align-self: flex-end; display: flex; gap: 4px; align-items: center; margin-top: -10px; }
  .icon-button :global(svg) { width: 15px; height: 15px; }
  .link { border: 0; padding: 2px 4px; font-size: var(--smaller); color: var(--muted); }
  .link:hover { background: transparent; color: var(--fg); text-decoration: underline; }
  @media (pointer: coarse) {
    .link { padding: 6px 8px; font-size: var(--small); }
  }
</style>
