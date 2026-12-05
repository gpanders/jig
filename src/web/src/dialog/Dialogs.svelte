<script lang="ts">
  import { workspace } from "../stream.ts";
  import Dialog from "./Dialog.svelte";

  const named = $derived(workspace.connections.size > 1);
</script>

{#each workspace.connections.values() as connection (connection)}
  {@const session = named ? connection.title(connection.root) || connection.root : ""}
  {#each connection.dialogs as dialog (dialog.id)}
    {@const asker = connection.asker(dialog.agent)}
    {@const from = session && asker && asker !== session ? `${session} · ${asker}` : session || asker}
    <Dialog {dialog} {connection} {from} />
  {/each}
{/each}
