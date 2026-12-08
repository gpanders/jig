<script lang="ts">
  import { usePane } from "../context.ts";
  import { rootId } from "../ids.ts";
  import { panesOf, type Tab } from "../layout.ts";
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
</script>

{#if dialogs.length > 0}
  <div class="dialogs">
    {#each dialogs as dialog (dialog.id)}
      {@const from = dialog.agent && rootId(dialog.agent) !== rootId(pane.agent) ? pane.connection.asker(dialog.agent) : ""}
      <Dialog {dialog} connection={pane.connection} {from} />
    {/each}
  </div>
{/if}

<style>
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
