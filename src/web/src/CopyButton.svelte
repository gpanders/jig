<script lang="ts">
  import Icon from "./Icon.svelte";
  import { resolveIcon } from "./icons.ts";
  import { app } from "./state.svelte.ts";

  let { label, value }: { label: string; value: string } = $props();

  let copied = $state(false);
  let timer: ReturnType<typeof setTimeout> | undefined;
  const iconName = $derived(copied ? "check" : "copy");
  const hasIcon = $derived(resolveIcon(iconName, app.options.icons) != null);

  $effect(() => () => clearTimeout(timer));

  async function copy() {
    try {
      await navigator.clipboard.writeText(value);
    } catch {
      return;
    }
    copied = true;
    clearTimeout(timer);
    timer = setTimeout(() => (copied = false), 1500);
  }
</script>

<button
  type="button"
  class="copy"
  class:copied
  class:icon-only={hasIcon}
  title={copied ? "Copied" : `Copy ${label}`}
  aria-label={copied ? `Copied ${label}` : `Copy ${label}`}
  onclick={copy}
>
  {#if hasIcon}
    <Icon name={iconName} />
  {:else}
    {copied ? "Copied" : "Copy"}
  {/if}
</button>

<style>
  .copy {
    display: inline-flex;
    align-items: center;
    justify-content: center;
    font-size: var(--tiny);
    padding: 1px 7px;
    border: 1px solid var(--line);
    border-radius: 5px;
    color: var(--muted);
    background: transparent;
    flex-shrink: 0;
  }
  .copy.icon-only {
    font-size: 11px;
    width: 22px;
    height: 22px;
    padding: 0;
    border-color: transparent;
  }
  .copy:hover {
    color: var(--fg);
    background: var(--hover);
  }
  .copy.copied {
    color: var(--added);
  }
</style>
