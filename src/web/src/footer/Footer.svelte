<script lang="ts">
  import Dialogs from "../dialog/Dialogs.svelte";
  import Composer from "./Composer.svelte";
  import Jobs from "./Jobs.svelte";
  import Queue from "./Queue.svelte";
  import { reloadAll } from "../connection.ts";
  import { app } from "../state.svelte.ts";
  import { formatElapsed, ticker } from "../time.svelte.ts";

  let runSince = $state(0);

  $effect.pre(() => {
    if (app.running) runSince = Date.now();
  });

  const retry = $derived(app.status?.retry ?? null);
  const waiting = $derived(retry?.next_attempt_ms != null);
  const retryClock = ticker(() => waiting, 250);
  const runClock = ticker(() => app.running && !app.status?.blocked && !app.status?.activity);

  const retryText = $derived.by(() => {
    if (!retry) return "";
    const label = retry.compaction ? "Retrying compaction" : "Retrying";
    const remaining = retry.next_attempt_ms == null ? 0 : retry.next_attempt_ms - retryClock.now;
    const head = remaining > 0
      ? `${label} (${retry.attempt}/${retry.max_attempts}) in ${Math.ceil(remaining / 1000)}s`
      : `${label} (${retry.attempt}/${retry.max_attempts})`;
    return retry.reason ? `${head}: ${retry.reason}` : head;
  });

  const line = $derived.by(() => {
    if (app.line) return app.line;
    const status = app.status;
    if (status?.blocked) return { text: `Waiting: ${status.blocked}`, kind: "blocked" };
    if (status?.activity) {
      const { text, progress } = status.activity;
      return { text: progress == null ? text : `${text} ${progress}%`, kind: "working" };
    }
    if (app.running) return { text: `Working · ${formatElapsed(runClock.now - runSince)}`, kind: "working" };
    return { text: "Ready", kind: "" };
  });
</script>

<footer>
  <div id="dialogs"><Dialogs /></div>
  <Jobs />
  {#if app.restartPending}
    <div id="restart-pending">
      {#if app.restartPending === "forcing restart"}
        <span id="restart-pending-text">Restarting now…</span>
      {:else}
        <span id="restart-pending-text">Pending restart ({app.restartPending})</span>
        <button id="restart-now" type="button" onclick={() => reloadAll(true)}>Restart now</button>
      {/if}
    </div>
  {/if}
  {#if retry}
    <div id="retry" class="notice warning">{retryText}</div>
  {/if}
  <Queue />
  <div class="status-row">
    <span id="status" class={line.kind}>
      {#if line.kind === "working"}<span class="spinner"></span>{/if}{line.text}
    </span>
  </div>
  <Composer />
</footer>
