<script lang="ts" generics="T extends string">
  import { labels } from "../state.svelte.ts";

  let { label, values, value = $bindable() }: { label: string; values: readonly T[]; value: T } = $props();
</script>

<div class="setting">
  <span class="label">{label}</span>
  <div class="segmented" role="radiogroup" aria-label={label}>
    {#each values as option (option)}
      <button type="button" role="radio" aria-checked={option === value} class:on={option === value} onclick={() => (value = option)}
        >{labels[option] ?? option}</button
      >
    {/each}
  </div>
</div>

<style>
  .setting { display: flex; flex-wrap: wrap; align-items: center; gap: 6px 12px; }
  .label { flex: 1; white-space: nowrap; }
  .segmented { display: flex; border: 1px solid var(--line); border-radius: 7px; padding: 2px; gap: 2px; }
  button { flex: 1; border: 0; border-radius: 5px; padding: 2px 10px; font-size: var(--smaller); }
  .on { background: var(--soft); font-weight: 600; }
</style>
