<script lang="ts">
  import {
    notificationPermission,
    notificationsSupported,
    requestNotificationPermission,
    type Permission,
  } from "../notifications.ts";
  import { push, setPush, setPushDetails } from "../push.svelte.ts";
  import { reloadAll } from "../stream.ts";
  import { app, choices, lookChoices } from "../state.svelte.ts";
  import Segmented from "./Segmented.svelte";

  let panel: HTMLElement;
  let permission = $state<Permission>(notificationPermission());
  const canNotify = notificationsSupported();

  $effect(() => {
    if (app.settingsOpen) {
      permission = notificationPermission();
      panel.showPopover();
    } else {
      panel.hidePopover();
    }
  });

  async function enableNotifications() {
    permission = await requestNotificationPermission();
    if (permission === "granted") app.look.notifications = true;
  }
</script>

<div id="settings" popover bind:this={panel} ontoggle={(event) => (app.settingsOpen = event.newState === "open")}>
  <Segmented label="Theme" values={lookChoices.theme} bind:value={app.look.theme} />
  <Segmented label="Reply font" values={lookChoices.font} bind:value={app.look.font} />
  <Segmented label="Appearance" values={lookChoices.scheme} bind:value={app.look.scheme} />
  <hr />
  <Segmented label="Tool presentation" values={choices.tool_presentation} bind:value={app.options.tool_presentation} />
  <Segmented label="Tool calls" values={choices.tools} bind:value={app.options.tools} />
  <Segmented label="Thinking" values={choices.thinking} bind:value={app.options.thinking} />
  <Segmented label="Timestamps" values={[false, true]} bind:value={app.options.timestamps} />
  <Segmented label="Cost" values={[false, true]} bind:value={app.options.cost} />
  {#if push.key}
    <div class="setting">
      <span>Notifications</span>
      <div class="segmented" role="radiogroup" aria-label="Notifications">
        {#each [false, true] as on (on)}
          <button type="button" role="radio" aria-checked={push.on === on} class:on={push.on === on} onclick={() => setPush(on)}
            >{on ? "On" : "Off"}</button
          >
        {/each}
      </div>
      {#if push.error}<span class="hint">{push.error}</span>{/if}
    </div>
    {#if push.on}
      <Segmented
        label="Session details in notifications"
        values={[false, true]}
        bind:value={() => push.details, (details) => setPushDetails(details)}
      />
    {/if}
  {:else if canNotify}
    <div class="setting">
      <span>Notifications</span>
      {#if permission === "granted"}
        <div class="segmented" role="radiogroup" aria-label="Notifications">
          <button
            type="button"
            role="radio"
            aria-checked={!app.look.notifications}
            class:on={!app.look.notifications}
            onclick={() => (app.look.notifications = false)}>Off</button
          >
          <button
            type="button"
            role="radio"
            aria-checked={app.look.notifications}
            class:on={app.look.notifications}
            onclick={() => (app.look.notifications = true)}>On</button
          >
        </div>
      {:else if permission === "denied"}
        <span class="hint">Blocked in browser</span>
      {:else}
        <button type="button" onclick={enableNotifications}>Enable</button>
      {/if}
    </div>
  {/if}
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
    position: fixed; inset: 46px 12px auto auto; margin: 0; width: min(290px, calc(100vw - 24px));
    background: var(--bg); color: var(--fg); border: 1px solid var(--line); border-radius: 10px; padding: 12px;
    box-shadow: 0 8px 24px rgb(0 0 0 / 12%); flex-direction: column; gap: 10px; font-size: var(--small);
  }
  [popover]:popover-open { display: flex; }
  @media (max-width: 760px) {
    [popover] {
      inset: auto 0 0; width: 100%; max-width: none; max-height: 85dvh; overflow-y: auto; border: 0;
      border-radius: 20px 20px 0 0; padding: 20px 16px calc(20px + env(safe-area-inset-bottom)); gap: 14px;
    }
    [popover]::backdrop { background: rgb(0 0 0 / 35%); }
    [popover] :global(button) { min-height: 40px; }
  }
  hr { border: 0; border-top: 1px solid var(--line); margin: 2px 0; width: 100%; }
  .setting { display: flex; flex-direction: column; gap: 4px; }
  .setting > span { color: var(--muted); font-size: var(--smaller); }
  .setting > .hint { color: var(--hint); font-size: var(--smaller); }
  .segmented { display: flex; border: 1px solid var(--line); border-radius: 7px; padding: 2px; gap: 2px; }
  .segmented button { flex: 1; border: 0; border-radius: 5px; padding: 2px 6px; font-size: var(--smaller); }
  .segmented .on { background: var(--soft); font-weight: 600; }
</style>
