<script lang="ts">
  import { app } from "../state.svelte.ts";
  import { hasFont } from "./fonts.ts";
  import { fonts } from "./rows.ts";

  let { path, label }: { path: keyof typeof fonts; label: string } = $props();

  const key = $derived(path.slice(5) as "reply" | "interface" | "code");
  const value = $derived(app.options.font[key]);
  const names = $derived(fonts[path].filter(hasFont));
  const listed = $derived(names.includes(value));
  const fallback = $derived(path === "font.code" ? "ui-monospace, monospace" : "system-ui, sans-serif");
  const family = (name: string) => (name === "system" ? fallback : `"${name}", ${fallback}`);

  function type(event: Event) {
    const input = event.currentTarget as HTMLInputElement;
    const name = input.value.trim();
    if (!app.set(path, name || "system")) input.value = listed ? "" : value;
  }
</script>

<div class="fonts" role="radiogroup" aria-label={label}>
  {#each names as name (name)}
    <button type="button" role="radio" aria-checked={name === value} class:on={name === value} onclick={() => app.set(path, name)}>
      <span class="sample" style:font-family={family(name)}>{path === "font.code" ? "if (x) { }" : "Aa Quick fox"}</span>
      <span class="name">{name === "system" ? "System" : name}</span>
    </button>
  {/each}
</div>
<label>
  <span>Another font on this device</span>
  <input type="text" placeholder="Type a name" autocomplete="off" autocapitalize="off" spellcheck="false" value={listed ? "" : value} onchange={type} />
</label>
{#if !hasFont(value)}<p>This device does not have {value}. The system font shows instead.</p>{/if}

<style>
  .fonts { display: grid; grid-template-columns: repeat(auto-fill, minmax(130px, 1fr)); gap: 8px; }
  button { min-width: 0; padding: 8px 12px; border-radius: 8px; text-align: left; }
  .on { border-color: var(--accent); background: color-mix(in srgb, var(--accent) 10%, transparent); }
  .sample, .name { display: block; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .sample { font-size: 1.0625rem; }
  .name { color: var(--muted); font-size: var(--smaller); }
  label { display: flex; align-items: center; gap: 12px; margin-top: 8px; color: var(--muted); }
  label span { flex: 1; }
  input { width: 150px; }
  p { margin: 6px 0 0; color: var(--warning); font-size: var(--smaller); }
  @media (max-width: 760px) { input { min-height: 40px; } }
</style>
