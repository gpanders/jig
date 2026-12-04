<script lang="ts">
  let { id, title, label, values, value, choose }: {
    id: string;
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

<span id={`${id}-picker`} class="picker">
  <span id={`${id}-label`} class="picker-label">{label}</span>
  <select {id} {title} bind:this={select} {value} onchange={() => choose(select!.value)}>
    {#each values as option (option)}
      <option selected={option === value}>{option}</option>
    {/each}
  </select>
</span>
