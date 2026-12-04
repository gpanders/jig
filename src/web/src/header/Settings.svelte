<script lang="ts">
  import { reloadAll } from "../connection.ts";
  import { app, choices, lookChoices } from "../state.svelte.ts";
  import Segmented from "./Segmented.svelte";

  let panel = $state<HTMLElement>();

  function outside(event: MouseEvent) {
    if (app.settingsOpen && !panel?.contains(event.target as Node)) app.settingsOpen = false;
  }
</script>

<svelte:document onclick={outside} onkeydown={(event) => event.key === "Escape" && (app.settingsOpen = false)} />

{#if app.settingsOpen}
  <div id="settings" bind:this={panel}>
    <div class="setting"><span>Theme</span><Segmented values={lookChoices.theme} value={app.look.theme} choose={(value) => (app.look.theme = value)} /></div>
    <div class="setting"><span>Reply font</span><Segmented values={lookChoices.font} value={app.look.font} choose={(value) => (app.look.font = value)} /></div>
    <div class="setting"><span>Appearance</span><Segmented values={lookChoices.scheme} value={app.look.scheme} choose={(value) => (app.look.scheme = value)} /></div>
    <hr />
    <div class="setting"><span>Tool calls</span><Segmented values={choices.tools} value={app.options.tools} choose={(value) => (app.options.tools = value)} /></div>
    <div class="setting"><span>Thinking</span><Segmented values={choices.thinking} value={app.options.thinking} choose={(value) => (app.options.thinking = value)} /></div>
    <div class="setting"><span>Timestamps</span><Segmented values={[false, true]} value={app.options.timestamps} choose={(value) => (app.options.timestamps = value)} /></div>
    <hr />
    <div class="row">
      <button
        id="restart"
        onclick={() => {
          app.settingsOpen = false;
          reloadAll();
        }}>Reload</button
      >
    </div>
  </div>
{/if}
