<script lang="ts">
  import { partName } from "../footer/value.ts";
  import ContextMeter from "../footer/ContextMeter.svelte";
  import Icon from "../Icon.svelte";
  import { resolveIcon } from "../icons.ts";
  import { defaultContextStyle, type FooterPart } from "../options.ts";
  import { app, small } from "../state.svelte.ts";
  import { toolLabel } from "../transcript/group.ts";
  import type { Page } from "./rows.ts";

  let { page }: { page: Page } = $props();

  const samples: Record<string, string> = {
    cwd: "~/work/app", title: "Fix the retry", model: "model", thinking: "high",
    "usage.cost": "$0.42", "usage.input": "68K in", "usage.output": "4K out", "usage.cache_hit": "91% cached",
  };
  const calls = [
    { name: "edit", icon: "pencil", args: "src/retry.ts" },
    { name: "bash", icon: "terminal", args: "npm test" },
  ];

  const options = $derived(app.options);
  const icons = $derived(options.tool_presentation === "icon" || options.tool_presentation === "both");
  const wide = $derived(!small.current);
</script>

{#snippet part(item: FooterPart)}
  {#if typeof item === "object" && "text" in item}
    <span>{item.text}</span>
  {:else if partName(item) === "context"}
    <ContextMeter usage={{ context_tokens: 68_000, context_window: 200_000 }} as={typeof item === "object" ? item.as : defaultContextStyle(!wide)} />
  {:else}
    <span>{samples[partName(item)!] ?? partName(item)}</span>
  {/if}
{/snippet}

<div class="preview" aria-hidden="true">
  {#if wide || page === "Look" || page === "Text"}
    {#if wide && options.timestamps}<p class="time">14:02</p>{/if}
    <p class="reply">The retry ran <b>twice</b> because the timer was not cleared. I moved it into <code>flush()</code>.</p>
  {/if}
  {#if wide || page === "Transcript"}
    {#if options.thinking !== "hidden"}
      <p class="thinking">Thinking{options.thinking === "expanded" ? ": the timer outlives the request, so a late reply starts it again." : "…"}</p>
    {/if}
    {#if options.tools === "coalesced"}
      <p class="call"><Icon name="chevron-right" class="chevron" /> 2 tool calls</p>
    {:else}
      {#each calls as call (call.name)}
        {@const icon = icons && !!resolveIcon(call.icon, options.icons)}
        {@const label = toolLabel(options.tool_presentation, call.name, icon)}
        <p class="call">{#if icon}<Icon name={call.icon} />{/if}{#if label}<b>{label}</b>{/if}<span>{call.args}</span></p>
        {#if options.tools === "expanded" && call.name === "bash"}<pre>42 tests passed</pre>{/if}
      {/each}
    {/if}
    {#if !wide && options.timestamps}<p class="time">14:02</p>{/if}
  {/if}
  {#if wide || page === "Footer"}
    <div class="footer">
      <div class="left">{#each options.footer.left as item}{@render part(item)}{/each}</div>
      <div class="right">{#each options.footer.right as item}{@render part(item)}{/each}</div>
    </div>
  {/if}
</div>

<style>
  .preview { display: flex; flex-direction: column; gap: 10px; min-width: 0; }
  p { margin: 0; }
  .reply { font-family: var(--reply-font); font-size: var(--reply-size); line-height: 1.6; }
  code { padding: 1px 5px; border-radius: 4px; background: var(--code-bg); color: var(--code); font-family: var(--mono); font-size: .86em; }
  .call { display: flex; align-items: center; gap: 7px; color: var(--muted); }
  .call b { font-weight: 600; }
  .call :global(svg) { width: 13px; height: 13px; }
  .thinking { color: var(--muted); font-style: italic; }
  .time { color: var(--muted); font-size: var(--small); }
  pre { padding: 6px 10px; border-radius: 6px; background: var(--soft); }
  .footer, .left, .right { display: flex; align-items: center; gap: 10px; min-width: 0; overflow: hidden; white-space: nowrap; }
  .footer { color: var(--muted); font-size: var(--smaller); }
  .left { flex: 1; }
  @media (min-width: 761px) {
    .footer { margin-top: auto; padding: 9px 11px; border: 1px solid var(--line); border-radius: 10px; }
    .preview { height: 100%; }
  }
</style>
