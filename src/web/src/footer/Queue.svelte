<script lang="ts">
  import { request } from "../rpc.ts";
  import { app, viewed } from "../state.svelte.ts";

  const recall = $derived(app.queued.length > 0 && app.available.has("recall"));
  const sendNow = $derived(app.queued.length > 0 && app.available.has("send_now"));
</script>

<div id="queue">
  {#each app.queued as text, index (index)}
    <div class="item user queued">{text}</div>
  {/each}
  {#if recall || sendNow}
    <div class="queue-actions">
      {#if recall}
        <button
          class="icon-button"
          title="Move the queued prompts back to the message box"
          onclick={() => request("run_action", { agent: viewed(), name: "recall" })}
        >
          <svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linejoin="round"><path d="M4 16l1-4 8.5-8.5 3 3L8 15z" /></svg>
        </button>
      {/if}
      {#if sendNow}
        <button
          class="link"
          title="Interrupt the current turn and send the queued prompts (Alt+Enter)"
          onclick={() => request("run_action", { agent: viewed(), name: "send_now" })}>Send now</button
        >
      {/if}
    </div>
  {/if}
</div>
