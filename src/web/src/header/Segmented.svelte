<script lang="ts" generics="T extends string | boolean">
  import { labels } from "../state.svelte.ts";

  let { label, values, value = $bindable() }: { label: string; values: readonly T[]; value: T } = $props();
</script>

<div class="setting">
  <span>{label}</span>
  <div class="segmented" role="radiogroup" aria-label={label}>
    {#each values as option (option)}
      <button type="button" role="radio" aria-checked={option === value} class:on={option === value} onclick={() => (value = option)}
        >{labels[String(option)] ?? String(option)}</button
      >
    {/each}
  </div>
</div>

<style>
  .setting { display: flex; flex-direction: column; gap: 4px; }
  .setting > span { color: var(--muted); font-size: var(--smaller); }
  .segmented { display: flex; border: 1px solid var(--line); border-radius: 7px; padding: 2px; gap: 2px; }
  button { flex: 1; border: 0; border-radius: 5px; padding: 2px 6px; font-size: var(--smaller); }
  .on { background: var(--soft); font-weight: 600; }
</style>
