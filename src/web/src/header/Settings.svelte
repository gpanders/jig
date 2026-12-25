<script lang="ts">
  import {
    notificationPermission,
    notificationsSupported,
    requestNotificationPermission,
    type Permission,
  } from "../notifications.ts";
  import { push, setNotify, setPush, setPushDetails } from "../push.svelte.ts";
  import Sheet from "../Sheet.svelte";
  import { app, choices, lookChoices, notifyEvents, small, type NotifyEvent } from "../state.svelte.ts";
  import { reloadAll } from "../stream.ts";
  import Segmented from "./Segmented.svelte";
  import Switch from "./Switch.svelte";

  const eventLabels: Record<NotifyEvent, { label: string; hint: string }> = {
    waiting: { label: "Questions", hint: "A session needs your answer" },
    failed: { label: "Failed runs", hint: "A run ends with an error" },
    finished: { label: "Finished runs", hint: "A run completes" },
    alert: { label: "Alerts from scripts", hint: "A script calls jig.notify with an alert" },
  };

  let dialog = $state<HTMLDialogElement>();
  let permission = $state<Permission>(notificationPermission());
  const canNotify = $derived(app.settingsOpen && notificationsSupported());
  const notifying = $derived(push.key ? push.on : permission === "granted" && app.look.notifications);
  const problem = $derived(push.key ? push.error : permission === "denied" ? "Blocked in browser" : "");

  const close = () => (app.settingsOpen = false);

  $effect(() => {
    if (app.settingsOpen) permission = notificationPermission();
  });

  $effect(() => {
    if (!dialog) return;
    if (app.settingsOpen && !dialog.open) dialog.showModal();
    else if (!app.settingsOpen && dialog.open) dialog.close();
  });

  async function setNotifications(on: boolean) {
    if (push.key) return setPush(on);
    if (on && permission !== "granted") permission = await requestNotificationPermission();
    app.look.notifications = on && permission === "granted";
  }
</script>

{#snippet settings()}
  <section>
    <h3>Appearance</h3>
    <Segmented label="Theme" values={lookChoices.theme} bind:value={app.look.theme} />
    <Segmented label="Mode" values={lookChoices.scheme} bind:value={app.look.scheme} />
    <Segmented label="Reply font" values={lookChoices.font} bind:value={app.look.font} />
  </section>
  <section>
    <h3>Transcript</h3>
    <Segmented label="Tool calls" values={choices.tools} bind:value={app.options.tools} />
    <Segmented label="Tool labels" values={choices.tool_presentation} bind:value={app.options.tool_presentation} />
    <Segmented label="Thinking" values={choices.thinking} bind:value={app.options.thinking} />
    <Switch label="Timestamps" on={app.options.timestamps} change={(on) => (app.options.timestamps = on)} />
    <Switch label="Cost" on={app.options.cost} change={(on) => (app.options.cost = on)} />
  </section>
  {#if push.key || canNotify}
    <section>
      <h3>Notifications</h3>
      <Switch
        label="Notifications"
        on={notifying}
        hint={problem}
        disabled={!push.key && permission === "denied"}
        change={setNotifications}
      />
      {#if notifying}
        <div class="events">
          {#each notifyEvents as event (event)}
            <Switch {...eventLabels[event]} on={app.look.notify[event]} change={(on) => setNotify(event, on)} />
          {/each}
        </div>
        {#if push.key}
          <Switch label="Show session details" hint="The title and the message" on={push.details} change={setPushDetails} />
        {/if}
      {/if}
    </section>
  {/if}
  <button
    type="button"
    class="reload"
    onclick={() => {
      close();
      reloadAll();
    }}>Reload jig</button
  >
{/snippet}

{#if small.current}
  <Sheet open={app.settingsOpen} tall label="Settings" {close}>
    <h2 class="sheet-title">Settings</h2>
    <div class="content">{@render settings()}</div>
  </Sheet>
{:else}
  <dialog
    class="settings"
    aria-label="Settings"
    bind:this={dialog}
    onclose={() => dialog && !dialog.open && close()}
    onclick={(event) => event.target === dialog && close()}
  >
    <div class="head">
      <h2>Settings</h2>
      <button type="button" class="icon-button" title="Close" aria-label="Close settings" onclick={close}>
        <svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" aria-hidden="true">
          <path d="m5 5 10 10M15 5 5 15" />
        </svg>
      </button>
    </div>
    <div class="content">{@render settings()}</div>
  </dialog>
{/if}

<style>
  dialog {
    position: fixed; margin: 10vh auto auto; width: min(520px, 92vw); max-height: 78vh; padding: 0; overflow: hidden;
    border: 1px solid var(--line); border-radius: 10px; background: var(--bg); color: var(--fg);
    box-shadow: 0 12px 40px rgb(0 0 0 / 22%); font-size: var(--small);
  }
  dialog[open] { display: flex; flex-direction: column; }
  dialog::backdrop { background: rgb(0 0 0 / 28%); }
  .head { display: flex; align-items: center; padding: 10px 12px 10px 16px; border-bottom: 1px solid var(--line); }
  .head h2 { flex: 1; margin: 0; font-size: var(--normal); font-weight: 600; }
  .content { display: flex; flex-direction: column; gap: 20px; overflow-y: auto; }
  dialog .content { padding: 16px; }
  section { display: flex; flex-direction: column; gap: 10px; }
  h3 { margin: 0; color: var(--muted); font-size: var(--smaller); font-weight: 600; }
  .events { display: flex; flex-direction: column; gap: 10px; padding-left: 14px; border-left: 2px solid var(--line); }
  .reload { align-self: start; }
  @media (max-width: 760px) {
    section, .events { gap: 4px; }
    .content :global(.setting) { min-height: 44px; }
    .content :global(.segmented button) { min-height: 34px; }
    .reload { min-height: 44px; }
  }
</style>
