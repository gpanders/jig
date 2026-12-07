<script lang="ts">
  import { usePane } from "../context.ts";
  import { agentNumber } from "../ids.ts";

  const pane = usePane();
  const feed = $derived(pane.feed);
  const recall = $derived(feed.queued.length > 0 && feed.available.has("recall"));
  const sendNow = $derived(feed.queued.length > 0 && feed.available.has("send_now"));
</script>

{#if feed.queued.length > 0}
  <div class="queue">
    {#each feed.queued as prompt, index (index)}
      <div class="queued">{#if prompt.from}{`agent ${agentNumber(prompt.from)}: `}{/if}{prompt.text}{#if prompt.images && prompt.images.length > 0}<div class="queued-images">{#each prompt.images as image, i (i)}<img class="queued-image" src={`data:${image.media_type};base64,${image.data}`} alt="" />{/each}</div>{/if}</div>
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
  </div>
{/if}

<style>
  .queue { display: flex; flex-direction: column; gap: 6px; }
  .queued {
    align-self: flex-end; max-width: 80%; background: var(--soft); padding: 8px 13px; border-radius: 14px;
    white-space: pre-wrap; overflow-wrap: anywhere; opacity: .55;
  }
  .queued-images { display: flex; flex-wrap: wrap; gap: 6px; margin-top: 4px; }
  .queued-images:first-child { margin-top: 0; }
  .queued-image { max-width: 96px; max-height: 72px; border-radius: 6px; object-fit: cover; display: block; }
  .actions { align-self: flex-end; display: flex; gap: 4px; align-items: center; }
  .icon-button :global(svg) { width: 15px; height: 15px; }
  .link { border: 0; padding: 2px 4px; font-size: var(--smaller); color: var(--muted); }
  .link:hover { background: transparent; color: var(--fg); text-decoration: underline; }
  @media (pointer: coarse) {
    .link { padding: 6px 8px; font-size: var(--small); }
  }
</style>
