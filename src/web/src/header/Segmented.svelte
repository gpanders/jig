<script lang="ts" generics="T extends string | boolean">
  import { labels } from "../state.svelte.ts";

  let { values, value, choose }: { values: readonly T[]; value: T; choose: (value: T) => void } = $props();
</script>

<div class="segmented">
  {#each values as option (option)}
    <button type="button" class:on={option === value} onclick={() => choose(option)}>{labels[String(option)] ?? String(option)}</button>
  {/each}
</div>
