<script lang="ts">
  import Icon from "./Icon.svelte";
  import type { PartInput } from "./render.ts";

  let { input, onSubmit }: {
    input: PartInput;
    onSubmit: (input: PartInput, value: string) => Promise<boolean>;
  } = $props();

  let text = $state("");
  let synced = $state<string | undefined>(undefined);
  let busy = $state(false);

  const buttonLabel = $derived(input.label || "Submit");
  const buttonTitle = $derived(buttonLabel !== input.action ? `${buttonLabel} (${input.action})` : input.action);

  $effect(() => {
    const next = input.value ?? "";
    if (next !== synced) {
      synced = next;
      text = next;
    }
  });

  async function submit(event: SubmitEvent) {
    event.preventDefault();
    event.stopPropagation();
    if (busy) return;
    busy = true;
    try {
      const ok = await onSubmit(input, text);
      if (ok) text = "";
    } finally {
      busy = false;
    }
  }
</script>

<!-- Can sit inside a <pre>, so the markup has no whitespace between tags. -->
<form class="part-input-bar" onsubmit={submit}><input type="text" class="part-input-field" bind:value={text} placeholder={input.placeholder ?? ""} disabled={busy} /><button type="submit" class="part-input-submit" disabled={busy} title={buttonTitle}>{#if input.icon}<Icon name={input.icon} class="part-input-icon" />{/if}<span>{buttonLabel}</span></button></form>

<style>
  .part-input-bar {
    display: flex;
    align-items: center;
    gap: 6px;
    white-space: normal;
    font-family: var(--sans);
  }
  .part-input-field {
    flex: 1;
    min-width: 0;
    padding: 4px 8px;
    border: 1px solid var(--line);
    border-radius: 6px;
    background: var(--code-bg);
    color: var(--fg);
    font: var(--small)/1.4 var(--sans);
  }
  .part-input-field::placeholder {
    color: var(--muted);
  }
  .part-input-field:focus {
    outline: none;
    border-color: var(--accent);
  }
  .part-input-field:disabled {
    opacity: 0.55;
  }
  .part-input-submit {
    flex: none;
    display: inline-flex;
    align-items: center;
    gap: 5px;
    padding: 4px 10px;
    border: 1px solid var(--line);
    border-radius: 6px;
    background: transparent;
    color: var(--muted);
    font: var(--small)/1.4 var(--sans);
    cursor: pointer;
    white-space: nowrap;
  }
  .part-input-submit :global(.part-input-icon) {
    width: 13px;
    height: 13px;
    flex: none;
  }
  .part-input-submit:hover:not(:disabled) {
    color: var(--fg);
    border-color: var(--accent);
    background: var(--hover, transparent);
  }
  .part-input-submit:disabled {
    opacity: 0.55;
    cursor: default;
  }
</style>
