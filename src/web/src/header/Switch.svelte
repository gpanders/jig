<script lang="ts">
  let { label, on, disabled = false, hint = "", change }: {
    label: string;
    on: boolean;
    disabled?: boolean;
    hint?: string;
    change: (on: boolean) => void;
  } = $props();
</script>

<button type="button" class="setting" role="switch" aria-label={label} aria-checked={on} {disabled} onclick={() => change(!on)}>
  <span class="text">
    {label}
    {#if hint}<span class="hint">{hint}</span>{/if}
  </span>
  <span class="track" class:on></span>
</button>

<style>
  button { display: flex; align-items: center; gap: 12px; width: 100%; padding: 0; border: 0; border-radius: 0; background: none; color: var(--fg); text-align: left; }
  button:disabled { cursor: default; }
  button:disabled .track { opacity: .5; }
  .text { flex: 1; min-width: 0; }
  .hint { display: block; color: var(--muted); font-size: var(--smaller); }
  .track { position: relative; flex-shrink: 0; width: 36px; height: 22px; border-radius: 11px; background: var(--faint); transition: background .15s; }
  .track::after {
    content: ""; position: absolute; top: 2px; left: 2px; width: 18px; height: 18px; border-radius: 50%;
    background: #fff; transition: transform .15s;
  }
  .track.on { background: var(--accent); }
  .track.on::after { transform: translateX(14px); }
  @media (prefers-reduced-motion: reduce) { .track, .track::after { transition: none; } }
</style>
