<script lang="ts">
  import { reloadAll } from "../stream.ts";
  import { app, choices, lookChoices } from "../state.svelte.ts";
  import Segmented from "./Segmented.svelte";

  let panel: HTMLElement;

  $effect(() => {
    if (app.settingsOpen) panel.showPopover();
    else panel.hidePopover();
  });
</script>

<div id="settings" popover bind:this={panel} ontoggle={(event) => (app.settingsOpen = event.newState === "open")}>
  <Segmented label="Theme" values={lookChoices.theme} bind:value={app.look.theme} />
  <Segmented label="Reply font" values={lookChoices.font} bind:value={app.look.font} />
  <Segmented label="Appearance" values={lookChoices.scheme} bind:value={app.look.scheme} />
  <hr />
  <Segmented label="Tool calls" values={choices.tools} bind:value={app.options.tools} />
  <Segmented label="Thinking" values={choices.thinking} bind:value={app.options.thinking} />
  <Segmented label="Timestamps" values={[false, true]} bind:value={app.options.timestamps} />
  <Segmented label="Cost" values={[false, true]} bind:value={app.options.cost} />
  <hr />
  <div>
    <button
      onclick={() => {
        app.settingsOpen = false;
        reloadAll();
      }}>Reload</button
    >
  </div>
</div>

<style>
  [popover] {
    position: fixed; inset: 46px 12px auto auto; margin: 0; width: 290px;
    background: var(--bg); color: var(--fg); border: 1px solid var(--line); border-radius: 10px; padding: 12px;
    box-shadow: 0 8px 24px rgb(0 0 0 / 12%); flex-direction: column; gap: 10px; font-size: var(--small);
  }
  [popover]:popover-open { display: flex; }
  hr { border: 0; border-top: 1px solid var(--line); margin: 2px 0; width: 100%; }
</style>
