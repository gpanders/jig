<script lang="ts">
  import Dialogs from "../dialog/Dialogs.svelte";
  import Composer from "./Composer.svelte";
  import Jobs from "./Jobs.svelte";
  import Queue from "./Queue.svelte";
  import { usePane } from "../context.ts";
  import { reloadAll, workspace } from "../stream.ts";
  import { formatElapsed, ticker } from "../time.svelte.ts";

  const pane = usePane();
  const feed = $derived(pane.feed);
  const connection = $derived(pane.connection);

  const retry = $derived(feed.status?.retry ?? null);
  const waiting = $derived(retry?.next_attempt_ms != null);
  const started = $derived(feed.status?.run?.started_ms ?? null);
  const retryClock = ticker(() => waiting, 250);
  const runClock = ticker(() => feed.running && !feed.status?.blocked && !feed.status?.activity);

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
    if (connection.line) return connection.line;
    const status = feed.status;
    if (status?.blocked) return { text: `Waiting: ${status.blocked}`, kind: "blocked" };
    if (status?.activity) {
      const { text, progress } = status.activity;
      return { text: progress == null ? text : `${text} ${progress}%`, kind: "working" };
    }
    if (feed.running) {
      return {
        text: started != null ? `Working · ${formatElapsed(runClock.now - started)}` : "Working",
        kind: "working",
      };
    }
    return { text: "Ready", kind: "" };
  });
</script>

<footer>
  {#if workspace.focused === pane}<div class="dialogs"><Dialogs /></div>{/if}
  <Jobs />
  {#if connection.restartPending}
    <div class="restart">
      {#if connection.restartPending === "forcing restart"}
        <span>Restarting now…</span>
      {:else}
        <span>Pending restart ({connection.restartPending})</span>
        <button type="button" onclick={() => reloadAll(true, connection)}>Restart now</button>
      {/if}
    </div>
  {/if}
  {#if retry}
    <div class="retry">{retryText}</div>
  {/if}
  <Queue />
  <div class="status {line.kind}">
    <span>{#if line.kind === "working"}<span class="spinner"></span>{/if}{line.text}</span>
  </div>
  <Composer />
</footer>

<style>
  footer {
    padding: 0 max(20px, calc((100% - var(--column)) / 2)) 16px;
    display: flex; flex-direction: column; gap: 6px;
  }
  .dialogs { display: contents; }
  .retry { white-space: pre-wrap; overflow-wrap: anywhere; color: var(--warning); font-size: var(--small); }
  .restart {
    display: flex; align-items: center; gap: 10px; padding: 6px 10px;
    border: 1px solid var(--warning); border-radius: 8px; font-size: var(--small);
  }
  .restart span { flex: 1; min-width: 0; color: var(--warning); }
  .restart button { font-size: var(--smaller); padding: 2px 8px; flex-shrink: 0; }
  .status { display: flex; gap: 8px; align-items: center; min-height: 22px; font-size: var(--smaller); color: var(--muted); }
  .status.working { color: var(--accent); }
  .status.blocked { color: var(--warning); }
  .spinner {
    display: inline-block; width: 10px; height: 10px; margin-right: 6px; vertical-align: -1px;
    border: 2px solid currentColor; border-right-color: transparent; border-radius: 50%; animation: spin .8s linear infinite;
  }
  @keyframes spin { to { transform: rotate(360deg); } }
</style>
