<script lang="ts">
  import { usePane } from "../context.ts";
  import { rootId } from "../ids.ts";
  import { panesOf, type Tab } from "../layout.ts";
  import { listShown } from "../screens.ts";
  import Sheet from "../Sheet.svelte";
  import { small } from "../state.svelte.ts";
  import { workspace } from "../stream.ts";
  import Dialog from "./Dialog.svelte";
  import { dialogsForPane } from "./scope.ts";

  let { tab }: { tab: Tab } = $props();

  const pane = usePane();
  const dialogs = $derived.by(() => {
    if (pane.connection.dialogs.length === 0) return [];
    const zoomed = tab.zoomed || small.current;
    const visible = zoomed
      ? tab.focused === pane.id ? [pane] : []
      : panesOf(tab.root)
          .map((id) => workspace.panes.get(id))
          .filter((candidate): candidate is typeof pane => candidate != null);
    return dialogsForPane(pane, visible, tab.focused);
  });

  let putAway = $state<number | null>(null);
  const newest = $derived(dialogs.at(-1)?.id ?? null);
  const away = $derived(newest != null && putAway === newest);
</script>

{#snippet list()}
    {#each dialogs as dialog (dialog.id)}
      {@const from = dialog.agent && rootId(dialog.agent) !== rootId(pane.agent) ? pane.connection.asker(dialog.agent) : ""}
      <Dialog {dialog} connection={pane.connection} {from} />
    {/each}
{/snippet}

{#if dialogs.length > 0}
  {#if small.current}
    {#if away}
      <div class="away">
        <span>{dialogs[0].activity}</span>
        <button type="button" onclick={() => (putAway = null)}>Answer</button>
      </div>
    {/if}
    <Sheet
      open={!away && !listShown() && workspace.tab === tab}
      label="Question"
      close={() => (putAway = newest)}
    >{@render list()}</Sheet>
  {:else}
    <div class="dialogs">{@render list()}</div>
  {/if}
{/if}

<style>
  .away {
    display: flex; align-items: center; gap: 12px; margin: 0 12px 8px; padding: 6px 6px 6px 14px; border-radius: 14px;
    background: color-mix(in srgb, var(--warning-dot) 14%, var(--bg)); color: var(--warning); font-size: var(--small);
  }
  .away span { flex: 1; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .away button { min-height: 44px; padding: 0 18px; border: 0; border-radius: 10px; background: var(--fg); color: var(--bg); font-weight: 600; }
  .dialogs {
    flex-shrink: 0;
    max-height: 50dvh;
    overflow-y: auto;
    padding: 10px max(20px, calc((100% - var(--column)) / 2)) 14px;
    border-top: 1px solid var(--line);
    background: var(--bg);
    display: flex;
    flex-direction: column;
    gap: 8px;
  }
</style>
