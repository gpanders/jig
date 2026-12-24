<script lang="ts">
  let { secondary = false, title, label, values, value, choose }: {
    secondary?: boolean;
    title: string;
    label: string;
    values: string[];
    value: string;
    choose: (value: string) => void;
  } = $props();

  let select = $state<HTMLSelectElement>();
  const canvas = document.createElement("canvas").getContext("2d")!;

  // A select is as wide as its longest option. Fit it to the chosen one.
  $effect(() => {
    if (!select) return;
    void values;
    const style = getComputedStyle(select);
    canvas.font = `${style.fontWeight} ${style.fontSize} ${style.fontFamily}`;
    const padding = parseFloat(style.paddingLeft) + parseFloat(style.paddingRight);
    select.style.width = `${Math.ceil(canvas.measureText(value).width + padding)}px`;
  });
</script>

<span class="picker" class:secondary>
  <span class="label">{label}</span>
  <select {title} bind:this={select} {value} onchange={() => choose(select!.value)}>
    {#each values as option (option)}
      <option selected={option === value}>{option}</option>
    {/each}
  </select>
</span>

<style>
  select {
    appearance: none; border: 0; background: transparent; padding: 2px 4px; border-radius: 5px;
    color: var(--fg); font-size: inherit; cursor: pointer;
  }
  select:hover { background: var(--hover); }
  .secondary select, .secondary .label { color: var(--muted); }
  .secondary { margin-left: -10px; }
  .label { display: none; }
  @media (max-width: 760px) {
    /* A short label shows the choice. The select lies over it, so a tap opens the system picker. */
    .picker { position: relative; display: inline-flex; align-items: center; min-width: 0; min-height: 44px; border-radius: 5px; }
    .picker:active { background: var(--hover); }
    .label {
      display: block; padding: 2px 4px; color: var(--fg);
      max-width: 30vw; overflow: hidden; text-overflow: ellipsis; white-space: nowrap;
    }
    select { position: absolute; inset: 0; width: 100% !important; opacity: 0; }
    .secondary { margin-left: -8px; }
  }
  @media (pointer: coarse) {
    select { font-size: max(16px, 1em); }
  }
</style>
