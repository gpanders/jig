<script lang="ts">
  import type { Level } from "$protocol";
  import { usePane } from "../context.ts";
  import { defaultContextStyle, type FooterPart } from "../options.ts";
  import { levels, small } from "../state.svelte.ts";
  import ContextMeter from "./ContextMeter.svelte";
  import Cwd from "./Cwd.svelte";
  import Picker from "./Picker.svelte";
  import { partName, usageText, variableRuns } from "./value.ts";

  let { part }: { part: FooterPart } = $props();

  const pane = usePane();
  const feed = $derived(pane.feed);
  const connection = $derived(pane.connection);
  const name = $derived(partName(part));
  const known = $derived(connection.known(pane.agent));
  const model = $derived(feed.selection.model);
  const choices = $derived(levels(connection.models, model));
  const cwd = $derived(connection.agents.get(pane.agent)?.cwd || connection.session?.cwd || "");
  const runs = $derived(name?.startsWith("var.") ? variableRuns(connection.varsFor(pane.agent)[name.slice(4)]) : []);
</script>

{#if typeof part === "object" && "text" in part}
  <span class="text">{part.text}</span>
{:else if name === "spacer"}
  <span class="spacer"></span>
{:else if name === "cwd"}
  {#if cwd}<Cwd {cwd} />{/if}
{:else if name === "title"}
  <span class="text title">{connection.agents.get(pane.agent)?.title ?? ""}</span>
{:else if name === "model"}
  {#if known}
    <Picker
      title="Model"
      label={model.split("/").pop() ?? ""}
      values={connection.chatModels.map((choice) => choice.name)}
      value={model}
      choose={(model) => connection.request("agent_update", { agent: pane.agent, model })}
    />
  {:else if model}
    <span class="text">{model.split("/").pop()}</span>
  {/if}
{:else if name === "thinking"}
  {#if known && choices.length > 0}
    <Picker
      secondary
      title="Thinking level"
      label={feed.selection.level ?? ""}
      values={choices}
      value={feed.selection.level ?? ""}
      choose={(level) => connection.request("agent_update", { agent: pane.agent, level: level as Level })}
    />
  {/if}
{:else if name === "context"}
  <ContextMeter usage={feed.usage} as={typeof part === "object" && "as" in part ? part.as : defaultContextStyle(small.current)} />
{:else if name?.startsWith("var.")}
  {#if runs.length > 0}
    <span class="text">{#each runs as run}<span class={run.role}>{run.text}</span>{/each}</span>
  {/if}
{:else if name}
  {@const text = usageText(name, feed.usage)}
  {#if text}<span class="text {name === 'usage.cost' ? 'cost' : ''}">{text}</span>{/if}
{/if}

<style>
  .spacer { flex: 1 1 0; min-width: 0; }
  .text { white-space: nowrap; font-variant-numeric: tabular-nums; }
  .title { min-width: 0; overflow: hidden; text-overflow: ellipsis; }
</style>
