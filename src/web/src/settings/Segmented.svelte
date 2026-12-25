<script lang="ts">
  let { label, names, value, change }: {
    label: string;
    names: Record<string, string>;
    value: string;
    change: (value: string) => void;
  } = $props();
</script>

<div class="segmented" role="radiogroup" aria-label={label}>
  {#each Object.entries(names) as [option, name] (option)}
    <button type="button" role="radio" aria-checked={option === value} class:on={option === value} onclick={() => change(option)}>{name}</button>
  {/each}
</div>

<style>
  .segmented { display: flex; gap: 2px; padding: 2px; border: 1px solid var(--line); border-radius: 7px; }
  button { flex: 1; border: 0; border-radius: 5px; padding: 2px 10px; font-size: var(--smaller); }
  .on { background: var(--soft); font-weight: 600; }
  @media (max-width: 760px) { button { min-height: 36px; } }
</style>
