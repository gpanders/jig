<script lang="ts">
  import { type Snippet, tick } from "svelte";

  interface Props {
    question?: string;
    /** Runs when the user confirms. The question stays until it settles. */
    confirm: () => void | Promise<void>;
    /** The content that the question replaces. A button in it calls `ask` on click. */
    children: Snippet<[ask: (event: MouseEvent) => void]>;
  }

  const { question = "", confirm, children }: Props = $props();
  let asking = $state(false);
  let busy = $state(false);
  let asker: HTMLElement | null = null;
  let content = $state<HTMLElement>();
  let cancelButton = $state<HTMLButtonElement>();

  async function ask(event: MouseEvent) {
    asker = event.currentTarget as HTMLElement;
    asking = true;
    await tick();
    cancelButton?.focus();
  }

  async function cancel() {
    asking = false;
    await tick();
    // A button that shows only while its row has the focus cannot take the focus directly.
    content?.querySelector("button")?.focus();
    asker?.focus();
  }

  async function accept() {
    busy = true;
    try {
      await confirm();
    } finally {
      busy = false;
      asking = false;
    }
  }

  function keydown(event: KeyboardEvent) {
    if (event.key !== "Escape") return;
    event.preventDefault();
    event.stopPropagation();
    void cancel();
  }

  function focusout(event: FocusEvent) {
    const next = event.relatedTarget as Node | null;
    if (next && !busy && !(event.currentTarget as HTMLElement).contains(next)) asking = false;
  }
</script>

<div class="content" hidden={asking} bind:this={content}>{@render children(ask)}</div>
{#if asking}
  <div
    class="confirm"
    class:row={question}
    role="alertdialog"
    tabindex="-1"
    aria-label={question || "Delete?"}
    onkeydown={keydown}
    onfocusout={focusout}
  >
    {#if question}<span class="confirm-text">{question}</span>{/if}
    <button type="button" class="confirm-yes" disabled={busy} onclick={accept}>{busy ? "Deleting…" : "Delete"}</button>
    <button type="button" class="confirm-no" bind:this={cancelButton} onclick={cancel}>Cancel</button>
  </div>
{/if}

<style>
  .content:not([hidden]) { display: contents; }
  .confirm { display: flex; align-items: center; gap: 6px; flex-shrink: 0; font-size: var(--tiny); }
  .row { padding: 5px 8px; border-radius: 6px; background: var(--soft); }
  .confirm-text { flex: 1; min-width: 0; color: var(--error); overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  button { flex-shrink: 0; padding: 1px 7px; font-size: inherit; }
  .confirm-yes { border-color: var(--error); color: var(--error); }
  .confirm-yes:hover { background: var(--removed-bg); }
  @media (max-width: 760px) {
    .confirm { font-size: var(--smaller); }
    button { padding: 3px 9px; }
  }
</style>
