<script lang="ts">
  import type { Block } from "./protocol.ts";

  let { block }: { block: Block } = $props();

  const encoder = new TextEncoder();
  const decoder = new TextDecoder();

  // A run's start and length count UTF-8 bytes.
  const runs = $derived.by(() => {
    const bytes = encoder.encode(block.text);
    return block.runs.map((run) => ({
      text: decoder.decode(bytes.subarray(run.start, run.start + run.len)),
      role: run.style?.role && run.style.role !== "normal" ? run.style.role : "",
      style: run.style ?? {},
    }));
  });
</script>

<span class="block">
  {#each runs as run, index (index)}<span
      class={run.role}
      class:bold={run.style.bold}
      class:italic={run.style.italic}
      class:prefix={run.style.prefix}>{run.text}</span
    >{/each}
</span>
