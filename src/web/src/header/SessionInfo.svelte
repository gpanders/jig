<script lang="ts">
  import type { AgentDetails, CacheWarmingInfo, CacheWarmingInfoReason, Usage, UsageReport } from "$protocol";
  import Icon from "../Icon.svelte";
  import { resolveIcon } from "../icons.ts";
  import { app } from "../state.svelte.ts";
  import { workspace } from "../stream.ts";
  import { cacheHit, sumUsage } from "../usage.ts";

  let dialog: HTMLDialogElement;
  let loading = $state(false);
  let error = $state("");
  let details = $state<AgentDetails | null>(null);
  let report = $state<UsageReport | null>(null);
  let copied = $state("");
  let seq = 0;

  function fetchInfo() {
    const pane = workspace.focused;
    if (!pane?.connection.session) {
      details = null;
      report = null;
      error = "No active session";
      loading = false;
      return;
    }
    const req = ++seq;
    loading = true;
    error = "";
    pane.connection.request("status", { agent: pane.agent, details: true, usage: true }, (result, err) => {
      if (req !== seq) return;
      loading = false;
      if (err) {
        error = err.message || err.code;
        return;
      }
      details = result?.details ?? null;
      report = result?.usage ?? null;
    });
  }

  $effect(() => {
    if (!app.sessionInfoOpen) {
      if (dialog?.open) dialog.close();
      return;
    }
    app.settingsOpen = false;
    app.paletteOpen = false;
    app.dirPickerOpen = false;
    copied = "";
    if (!dialog.open) dialog.showModal();
    fetchInfo();
  });

  function formatBytes(bytes: number | null): string {
    if (bytes == null) return "";
    if (bytes < 1024) return `${bytes} B`;
    if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KiB`;
    return `${(bytes / (1024 * 1024)).toFixed(1)} MiB`;
  }

  function formatCount(n: number): string {
    return n.toLocaleString();
  }

  function formatHit(usage: Usage): string | null {
    const hit = cacheHit(usage);
    return hit == null ? null : `${(hit * 100).toFixed(1)}%`;
  }

  function formatWarmDuration(seconds: number): string {
    const whole = Math.max(0, Math.floor(seconds));
    const mins = Math.floor(whole / 60);
    const secs = whole % 60;
    if (mins === 0) return `${secs}s`;
    if (secs === 0) return `${mins}m`;
    return `${mins}m ${secs}s`;
  }

  function warmReasonLabel(reason: CacheWarmingInfoReason): string {
    switch (reason) {
      case "break_even": return "break-even";
      case "max_idle": return "max idle";
      case "cache_miss": return "cache miss";
      case "failed": return "failed";
      case "no_cost": return "unpriced";
      case "no_discount": return "no cache discount";
      case "small_prefix": return "prefix < 4k";
      case "threads": return "threads";
      case "disabled": return "disabled";
    }
  }

  function formatCacheWarming(warming: CacheWarmingInfo): string {
    let text: string;
    switch (warming.state) {
      case "waiting": {
        const parts: string[] = [];
        if (warming.next_in_s != null) parts.push(`next in ${formatWarmDuration(warming.next_in_s)}`);
        if (warming.interval_s != null) parts.push(`every ${formatWarmDuration(warming.interval_s)}`);
        text = parts.length > 0 ? `waiting (${parts.join(" · ")})` : "waiting";
        break;
      }
      case "pinging":
        text = "pinging";
        break;
      case "stopped":
        text = warming.reason ? `stopped (${warmReasonLabel(warming.reason)})` : "stopped";
        break;
      case "unavailable":
        text = warming.reason ? `off (${warmReasonLabel(warming.reason)})` : "off";
        break;
      case "idle":
        text = warming.interval_s != null ? `idle (every ${formatWarmDuration(warming.interval_s)})` : "idle";
        break;
    }
    if (warming.pings > 0) {
      const unit = warming.pings === 1 ? "ping" : "pings";
      text += warming.cost_usd > 0
        ? ` · ${warming.pings} ${unit} ($${warming.cost_usd.toFixed(4)})`
        : ` · ${warming.pings} ${unit}`;
    }
    return text;
  }

  async function copy(label: string, value: string) {
    try {
      await navigator.clipboard.writeText(value);
      copied = label;
      setTimeout(() => {
        if (copied === label) copied = "";
      }, 1500);
    } catch {}
  }

  const totalUsage = $derived(report ? sumUsage(report.session) : null);
  const totalHit = $derived(totalUsage ? formatHit(totalUsage) : null);
  const modelRows = $derived(
    report
      ? Object.entries(report.session).map(([name, usage]) => ({
          name,
          usage,
          hit: formatHit(usage),
          cost: report?.costs[name] ?? null,
        }))
      : [],
  );
  const contextPct = $derived(
    report && report.context_window > 0
      ? ((report.context_tokens / report.context_window) * 100).toFixed(1)
      : null,
  );
  const cacheWarmingText = $derived(details?.cache ? formatCacheWarming(details.cache.warming) : null);
</script>

{#snippet copyButton(key: string, label: string, value: string)}
  {@const isCopied = copied === key}
  {@const iconName = isCopied ? "check" : "copy"}
  {@const hasIcon = resolveIcon(iconName, app.options.icons) != null}
  <button
    type="button"
    class="copy"
    class:copied={isCopied}
    class:icon-only={hasIcon}
    title={isCopied ? "Copied" : `Copy ${label}`}
    aria-label={isCopied ? `Copied ${label}` : `Copy ${label}`}
    onclick={() => copy(key, value)}
  >
    {#if hasIcon}
      <Icon name={iconName} />
    {:else}
      {isCopied ? "Copied" : "Copy"}
    {/if}
  </button>
{/snippet}

<dialog
  class="session-info"
  bind:this={dialog}
  aria-label="Session info"
  onclose={() => {
    if (!dialog.open) app.sessionInfoOpen = false;
  }}
  onclick={(event) => event.target === dialog && dialog.close()}
>
  <div class="head">
    <h2>Session info</h2>
    <button type="button" class="icon-button" title="Refresh" aria-label="Refresh session info" onclick={fetchInfo}>
      <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
        <path d="M21 12a9 9 0 1 1-2.64-6.36" />
        <path d="M21 3v6h-6" />
      </svg>
    </button>
    <button type="button" class="icon-button" title="Close" aria-label="Close session info" onclick={() => dialog.close()}>
      <svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" aria-hidden="true">
        <path d="m5 5 10 10M15 5 5 15" />
      </svg>
    </button>
  </div>

  {#if loading && !details}
    <div class="status">Loading…</div>
  {:else if error}
    <div class="status error">{error}</div>
  {:else if details}
    <div class="content">
      <dl class="fields">
        <dt>Session</dt>
        <dd class="copyable">
          <code class="mono">{details.session_id}</code>
          {@render copyButton("id", "session ID", details.session_id)}
        </dd>

        {#if details.agent_id && details.agent_id !== details.session_id}
          <dt>Agent</dt>
          <dd class="mono">{details.agent_id}{#if details.agent_name} ({details.agent_name}){/if}</dd>
        {/if}

        {#if details.title}
          <dt>Title</dt>
          <dd>{details.title}</dd>
        {/if}

        {#if details.cwd}
          <dt>Directory</dt>
          <dd class="copyable">
            <code class="mono path">{details.cwd}</code>
            {@render copyButton("cwd", "directory", details.cwd)}
          </dd>
        {/if}

        <dt>Journal</dt>
        <dd class="copyable">
          {#if details.journal_path}
            <code class="mono path">{details.journal_path}</code>
            {#if details.journal_bytes != null}<span class="muted">{formatBytes(details.journal_bytes)}</span>{/if}
            {@render copyButton("journal", "journal path", details.journal_path)}
          {:else}
            <span class="muted">unrecorded</span>
          {/if}
        </dd>

        {#if details.socket_path}
          <dt>Socket</dt>
          <dd class="copyable">
            <code class="mono path">{details.socket_path}</code>
            {@render copyButton("socket", "socket path", details.socket_path)}
          </dd>
        {/if}

        <dt>Core</dt>
        <dd class="nums">
          pid {details.pid} · {details.clients} {details.clients === 1 ? "UI" : "UIs"}
        </dd>

        {#if details.model}
          <dt>Model</dt>
          <dd class="mono">{details.model}{#if details.level} · {details.level}{/if}</dd>
        {/if}

        {#if report && report.context_window > 0}
          <dt>Context</dt>
          <dd class="nums">
            {formatCount(report.context_tokens)} / {formatCount(report.context_window)} ({contextPct}%)
          </dd>
        {/if}

        <dt>Messages</dt>
        <dd class="nums">
          {details.user_messages} prompts · {details.assistant_messages} replies · {details.tool_calls} tool calls · {details.compactions} compactions
        </dd>

        <dt>Activity</dt>
        <dd class="nums">
          {details.agents} {details.agents === 1 ? "agent" : "agents"} ({details.active_agents} active) · {details.total_jobs} {details.total_jobs === 1 ? "job" : "jobs"} ({details.running_jobs} running)
        </dd>

        {#if totalUsage && report}
          <dt>Tokens</dt>
          <dd class="nums">
            in {formatCount(totalUsage.input)} · out {formatCount(totalUsage.output)} · cache r {formatCount(totalUsage.cache_read)} / w {formatCount(totalUsage.cache_write)}
          </dd>
          {#if totalHit}
            <dt>Cache hit</dt>
            <dd class="nums">{totalHit}</dd>
          {/if}

          {#if report.cost.usd > 0}
            <dt>Cost</dt>
            <dd class="nums">
              ${report.cost.usd.toFixed(4)}{report.cost.unpriced > 0 ? "+" : ""}
            </dd>
          {/if}
        {/if}

        {#if cacheWarmingText}
          <dt>Cache warming</dt>
          <dd class="nums">{cacheWarmingText}</dd>
        {/if}
      </dl>

      {#if modelRows.length > 1}
        <div class="models">
          <h3>By model</h3>
          <table>
            <thead>
              <tr>
                <th>Model</th>
                <th class="num">In</th>
                <th class="num">Out</th>
                <th class="num">Cache</th>
                <th class="num">Hit</th>
                <th class="num">Cost</th>
              </tr>
            </thead>
            <tbody>
              {#each modelRows as row (row.name)}
                <tr>
                  <td class="mono">{row.name}</td>
                  <td class="num">{formatCount(row.usage.input)}</td>
                  <td class="num">{formatCount(row.usage.output)}</td>
                  <td class="num">{formatCount(row.usage.cache_read)}</td>
                  <td class="num">{row.hit ?? "—"}</td>
                  <td class="num">{row.cost != null ? `$${row.cost.toFixed(4)}` : "—"}</td>
                </tr>
              {/each}
            </tbody>
          </table>
        </div>
      {/if}
    </div>
  {/if}
</dialog>

<style>
  dialog.session-info {
    position: fixed;
    margin: 10vh auto auto;
    width: min(640px, 92vw);
    max-height: 78vh;
    padding: 0;
    border: 1px solid var(--line);
    border-radius: 10px;
    background: var(--bg);
    color: var(--fg);
    box-shadow: 0 12px 40px rgb(0 0 0 / 22%);
    overflow: hidden;
    font-size: var(--small);
  }
  dialog.session-info[open] {
    display: flex;
    flex-direction: column;
  }
  dialog.session-info::backdrop {
    background: rgb(0 0 0 / 28%);
  }
  .head {
    display: flex;
    align-items: center;
    gap: 4px;
    padding: 10px 12px 10px 16px;
    border-bottom: 1px solid var(--line);
  }
  .head h2 {
    margin: 0;
    flex: 1;
    font-size: var(--normal);
    font-weight: 600;
  }
  .status {
    padding: 20px 16px;
    color: var(--muted);
  }
  .status.error {
    color: var(--error);
  }
  .content {
    padding: 14px 16px 16px;
    overflow-y: auto;
    display: flex;
    flex-direction: column;
    gap: 14px;
  }
  .fields {
    margin: 0;
    display: grid;
    grid-template-columns: auto minmax(0, 1fr);
    gap: 8px 14px;
    align-items: baseline;
  }
  dt {
    color: var(--muted);
    font-size: var(--smaller);
    white-space: nowrap;
  }
  dd {
    margin: 0;
    min-width: 0;
    word-break: break-word;
  }
  .copyable {
    display: flex;
    align-items: center;
    gap: 8px;
    flex-wrap: wrap;
  }
  .mono {
    font-family: var(--mono);
    font-size: var(--smaller);
  }
  .path {
    overflow-wrap: anywhere;
  }
  .nums {
    font-variant-numeric: tabular-nums;
  }
  .muted {
    color: var(--muted);
    font-size: var(--smaller);
  }
  .copy {
    display: inline-flex;
    align-items: center;
    justify-content: center;
    font-size: var(--tiny);
    padding: 1px 7px;
    border: 1px solid var(--line);
    border-radius: 5px;
    color: var(--muted);
    background: transparent;
    flex-shrink: 0;
  }
  .copy.icon-only {
    font-size: 13px;
    width: 22px;
    height: 22px;
    padding: 0;
    border-color: transparent;
  }
  .copy:hover {
    color: var(--fg);
    background: var(--hover);
  }
  .copy.copied {
    color: var(--added);
  }
  .models h3 {
    margin: 0 0 6px;
    font-size: var(--smaller);
    font-weight: 600;
    color: var(--muted);
  }
  table {
    width: 100%;
    border-collapse: collapse;
    font-size: var(--smaller);
  }
  th, td {
    padding: 4px 6px;
    text-align: left;
    border-bottom: 1px solid var(--line);
  }
  th {
    color: var(--muted);
    font-weight: 500;
  }
  .num {
    text-align: right;
    font-variant-numeric: tabular-nums;
  }
</style>
