<script lang="ts">
  import Composer from "./Composer.svelte";
  import Jobs from "./Jobs.svelte";
  import { usePane } from "../context.ts";
  import { statusLine } from "../live.ts";
  import { small } from "../state.svelte.ts";
  import { cancelReload, reloadAll } from "../stream.ts";
  import { ticker } from "../time.svelte.ts";

  const pane = usePane();
  const feed = $derived(pane.feed);
  const connection = $derived(pane.connection);

  const turn = $derived(connection.turn(pane.agent));
  const retry = $derived(turn.retry);
  const waiting = $derived(retry?.next_attempt_ms != null);
  const started = $derived(turn.started_ms);
  const retryClock = ticker(() => waiting, 250);
  const runClock = ticker(() => !connection.line && started != null);

  const retryText = $derived.by(() => {
    if (!retry) return "";
    const label = retry.compaction ? "Retrying compaction" : "Retrying";
    const remaining = retry.next_attempt_ms == null ? 0 : retry.next_attempt_ms - retryClock.now;
    const head = remaining > 0
      ? `${label} (${retry.attempt}/${retry.max_attempts}) in ${Math.ceil(remaining / 1000)}s`
      : `${label} (${retry.attempt}/${retry.max_attempts})`;
    return retry.reason ? `${head}: ${retry.reason}` : head;
  });

  const line = $derived(statusLine(connection.line, turn, feed.running, runClock.now));
</script>

<footer>
  {#if !small.current}<Jobs />{/if}
  {#if !("none" in connection.restartPending)}
    <div class="restart">
      {#if "forcing" in connection.restartPending}
        <span>Restarting now…</span>
      {:else}
        <span>Pending restart ({connection.restartPending.waiting})</span>
        <button type="button" onclick={() => cancelReload(connection)}>Cancel</button>
        <button type="button" onclick={() => reloadAll(true, connection)}>Restart now</button>
      {/if}
    </div>
  {/if}
  {#if retry}
    <div class="retry">{retryText}</div>
  {/if}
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
  .retry { white-space: pre-wrap; overflow-wrap: anywhere; color: var(--warning); font-size: var(--small); }
  .restart {
    display: flex; align-items: center; gap: 10px; padding: 6px 10px;
    border: 1px solid var(--warning); border-radius: 8px; font-size: var(--small);
  }
  .restart span { flex: 1; min-width: 0; color: var(--warning); }
  .restart button { font-size: var(--smaller); padding: 2px 8px; flex-shrink: 0; }
  .status { display: flex; gap: 8px; align-items: center; min-height: 22px; font-size: var(--smaller); font-variant-numeric: tabular-nums; color: var(--muted); }
  .status.working { color: var(--accent); }
  .status.blocked { color: var(--warning); }
  @media (max-width: 760px) {
    footer { padding: 0 12px calc(12px + env(safe-area-inset-bottom)); }
    .status { padding: 0 4px; font-size: var(--small); }
  }
  .spinner {
    display: inline-block; width: 10px; height: 10px; margin-right: 6px; vertical-align: -1px;
    border: 2px solid currentColor; border-right-color: transparent; border-radius: 50%; animation: spin .8s linear infinite;
  }
  @keyframes spin { to { transform: rotate(360deg); } }
</style>
