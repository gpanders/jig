<script lang="ts">
  import { workspace } from "../stream.ts";
  import Dialog from "./Dialog.svelte";

  const named = $derived(workspace.connections.size > 1);
  const open = $derived.by(() => {
    for (const connection of workspace.connections.values()) {
      if (connection.dialogs.length > 0) return true;
    }
    return false;
  });
</script>

{#if open}
  <div class="dialogs">
    {#each workspace.connections.values() as connection (connection)}
      {@const session = named ? connection.title(connection.root) || connection.root : ""}
      {#each connection.dialogs as dialog (dialog.id)}
        {@const asker = connection.asker(dialog.agent)}
        {@const from = session && asker && asker !== session ? `${session} · ${asker}` : session || asker}
        <Dialog {dialog} {connection} {from} />
      {/each}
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
