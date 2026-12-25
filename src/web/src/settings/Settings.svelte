<script lang="ts">
  import { notificationPermission, notificationsSupported, requestNotificationPermission, type Permission } from "../notifications.ts";
  import { fontSizes, luaFor, type Path } from "../options.ts";
  import { push, setNotify, setPush, setPushDetails } from "../push.svelte.ts";
  import { app } from "../state.svelte.ts";
  import { reloadAll } from "../stream.ts";
  import { showToast } from "../toast.svelte.ts";
  import FontPicker from "./FontPicker.svelte";
  import FooterEditor from "./FooterEditor.svelte";
  import Preview from "./Preview.svelte";
  import { findRows, pages, rows, type Page, type Row } from "./rows.ts";
  import Segmented from "./Segmented.svelte";
  import Switch from "./Switch.svelte";

  let dialog: HTMLDialogElement;
  let page = $state<Page>("Look");
  let query = $state("");
  let searching = $state(false);
  let copied = $state(false);
  let permission = $state<Permission>(notificationPermission());

  const canNotify = $derived(push.key != null || notificationsSupported());
  const notifying = $derived(push.key ? push.on : permission === "granted" && app.look.notifications);
  const problem = $derived(push.key ? push.error : permission === "denied" ? "Blocked in browser" : "");
  const found = $derived(query.trim() ? findRows(query) : null);
  const shown = $derived((found ?? rows.filter((row) => row.page === page)).filter(available));
  const shownPages = $derived(found ? pages.filter((name) => shown.some((row) => row.page === name)) : [page]);
  const count = $derived(Object.keys(app.device).length);

  const close = () => (app.settingsOpen = false);

  $effect(() => {
    if (app.settingsOpen && !dialog.open) {
      permission = notificationPermission();
      query = "";
      searching = false;
      dialog.showModal();
      dialog.focus();
    } else if (!app.settingsOpen && dialog.open) {
      dialog.close();
    }
  });

  function available(row: Row): boolean {
    if (row.page !== "Notifications") return true;
    if (row.kind === "notifications") return canNotify;
    if (row.kind === "details") return push.key != null && notifying;
    return canNotify && notifying;
  }

  async function setNotifications(on: boolean) {
    if (push.key) return setPush(on);
    if (on && permission !== "granted") permission = await requestNotificationPermission();
    app.look.notifications = on && permission === "granted";
  }

  async function copy() {
    try {
      await navigator.clipboard.writeText(luaFor(app.device));
      copied = true;
      setTimeout(() => (copied = false), 1500);
    } catch {
      showToast("err", "Cannot copy to the clipboard");
    }
  }
</script>

{#snippet mark(path: Path)}
  {#if path in app.device}
    <span class="mark-text device">
      Changed on this device
      <button type="button" aria-label={`Reset ${rows.find((row) => row.id === path)?.label}`} onclick={() => app.reset(path)}>Reset</button>
    </span>
  {:else if path in app.given}
    <span class="mark-text given">Set in init.lua</span>
  {/if}
{/snippet}

{#snippet control(row: Row)}
  {#if row.kind === "switch"}
    <div class="row"><Switch label={row.label} on={app.options[row.id]} change={(on) => app.set(row.id, on)} /></div>
    {@render mark(row.id)}
  {:else if row.kind === "notifications"}
    <div class="row">
      <Switch label={row.label} on={notifying} hint={problem} disabled={!push.key && permission === "denied"} change={setNotifications} />
    </div>
  {:else if row.kind === "event"}
    <div class="row"><Switch label={row.label} hint={row.hint} on={app.look.notify[row.event]} change={(on) => setNotify(row.event, on)} /></div>
  {:else if row.kind === "details"}
    <div class="row"><Switch label={row.label} hint={row.hint} on={push.details} change={setPushDetails} /></div>
  {:else if row.kind === "choice" || row.kind === "size"}
    <div class="row">
      <span class="label">{row.label}</span>
      {#if row.kind === "choice"}
        <Segmented label={row.label} names={row.names} value={app.options[row.id]} change={(value) => app.set(row.id, value)} />
      {:else}
        <span class="muted">{app.options.font.size}</span>
        <input
          type="range"
          aria-label={row.label}
          min={fontSizes.min}
          max={fontSizes.max}
          value={app.options.font.size}
          oninput={(event) => app.set(row.id, event.currentTarget.valueAsNumber)}
        />
      {/if}
    </div>
    {@render mark(row.id)}
  {:else}
    <div class="block">
      {#if row.label !== row.page}<span class="label">{row.label}</span>{/if}
      {@render mark(row.id)}
      {#if row.kind === "font"}<FontPicker path={row.id} label={row.label} />{:else}<FooterEditor />{/if}
    </div>
  {/if}
{/snippet}

{#snippet search()}
  <input type="search" aria-label="Search settings" placeholder="Search" autocomplete="off" bind:value={query} />
{/snippet}

<!-- svelte-ignore a11y_click_events_have_key_events, a11y_no_noninteractive_element_interactions -->
<dialog
  class="settings"
  tabindex="-1"
  aria-label="Settings"
  bind:this={dialog}
  onclose={() => !dialog.open && app.settingsOpen && close()}
  onclick={(event) => event.target === dialog && close()}
>
  <div class="frame" class:searching>
    <div class="head">
      <h2>Settings</h2>
      <button type="button" class="icon-button find" aria-label="Search settings" onclick={() => (searching = true)}>
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" aria-hidden="true"><circle cx="11" cy="11" r="6" /><path d="m16 16 4.5 4.5" /></svg>
      </button>
      <button type="button" class="icon-button" aria-label="Close settings" onclick={close}>
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" aria-hidden="true"><path d="m6 6 12 12M18 6 6 18" /></svg>
      </button>
    </div>
    <div class="search">
      {@render search()}
      <button
        type="button"
        class="cancel"
        onclick={() => {
          query = "";
          searching = false;
        }}>Cancel</button
      >
    </div>
    <nav aria-label="Settings pages">
      {#each pages as name (name)}
        <button
          type="button"
          class:on={!found && name === page}
          aria-current={!found && name === page ? "page" : undefined}
          onclick={(event) => {
            page = name;
            query = "";
            event.currentTarget.scrollIntoView({ block: "nearest", inline: "center" });
          }}>{name}</button
        >
      {/each}
    </nav>
    {#if app.settingsOpen}
      {#if !(found || page === "Notifications")}<div class="sample"><Preview {page} /></div>{/if}
      <div class="content">
        {#each shownPages as name (name)}
          <section>
            <h3>{name}</h3>
            {#each shown.filter((row) => row.page === name) as row (row.id)}{@render control(row)}{/each}
          </section>
        {/each}
        {#if shown.length === 0}
          <p class="muted">{found ? "No matching settings" : "This browser cannot show notifications here"}</p>
        {/if}
      </div>
    {/if}
    <div class="foot">
      <button
        type="button"
        onclick={() => {
          close();
          reloadAll();
        }}>Reload jig</button
      >
      {#if count > 0}
        <button type="button" onclick={copy}>{copied ? "Copied" : "Copy as Lua"}</button>
        <button type="button" onclick={() => app.reset()}>Reset</button>
        <span class="muted">{count === 1 ? "1 change" : `${count} changes`} on this device</span>
      {/if}
      <button type="button" class="primary" onclick={close}>Done</button>
    </div>
  </div>
</dialog>

<style>
  dialog {
    width: min(980px, 94vw); height: min(680px, 88vh); max-width: none; max-height: none; margin: auto; padding: 0; overflow: hidden;
    border: 1px solid var(--line); border-radius: 12px; background: var(--bg); color: var(--fg); font-size: var(--font);
    box-shadow: 0 16px 48px rgb(0 0 0 / 28%);
  }
  dialog:focus { outline: 0; }
  dialog::backdrop { background: rgb(0 0 0 / 32%); }
  .frame {
    display: grid; height: 100%; grid-template-columns: 180px minmax(0, 1fr) 320px; grid-template-rows: auto auto minmax(0, 1fr) auto;
    grid-template-areas: "head content sample" "search content sample" "nav content sample" "foot foot foot";
  }
  .head { grid-area: head; display: flex; align-items: center; padding: 14px 8px 8px 18px; background: var(--panel); }
  h2 { flex: 1; margin: 0; font-size: 1.0625rem; }
  .head .icon-button svg { width: 18px; height: 18px; }
  .find, .cancel { display: none; }
  .search { grid-area: search; padding: 0 10px 10px; background: var(--panel); }
  .search input { width: 100%; padding: 6px 10px; background: var(--soft); border-color: transparent; }
  nav { grid-area: nav; display: flex; flex-direction: column; gap: 2px; padding: 0 10px; background: var(--panel); }
  nav button { border: 0; padding: 7px 10px; text-align: left; color: var(--muted); }
  nav .on { background: var(--soft); color: var(--fg); font-weight: 600; }
  .content { grid-area: content; grid-column-end: span 1; padding: 18px 22px 24px; overflow-y: auto; border-left: 1px solid var(--line); }
  .frame:not(:has(.sample)) .content { grid-column: 2 / 4; }
  .sample { grid-area: sample; min-width: 0; padding: 20px 18px; overflow: hidden; border-left: 1px solid var(--line); background: var(--panel); }
  h3 { margin: 0 0 10px; font-size: 1.125rem; }
  section + section { margin-top: 26px; }
  .row { display: flex; align-items: center; gap: 12px; min-height: 46px; }
  .row > .label { flex: 1; }
  .row, .block { border-top: 1px solid var(--line); }
  h3 + .row, h3 + .block { border-top: 0; }
  .block { padding: 12px 0 14px; }
  .block > .label { display: block; margin-bottom: 8px; }
  .mark-text { display: block; margin: -8px 0 10px; font-size: var(--smaller); }
  .block > .mark-text { margin-top: -6px; }
  .device { color: var(--accent); }
  .given { color: var(--hint); }
  .mark-text button { margin-left: 6px; padding: 0; border: 0; color: var(--muted); text-decoration: underline; }
  .mark-text button:hover { background: none; }
  input[type="range"] { width: 160px; padding: 0; accent-color: var(--accent); }
  .foot { grid-area: foot; display: flex; align-items: center; gap: 10px; padding: 10px 14px; border-top: 1px solid var(--line); }
  .foot .muted { font-size: var(--small); }
  .primary { margin-left: auto; border-color: transparent; background: var(--fg); color: var(--bg); font-weight: 600; }
  .primary:hover { background: var(--fg); }
  @media (max-width: 760px) {
    dialog { inset: 0; width: 100%; height: 100dvh; margin: 0; border: 0; border-radius: 0; }
    .frame {
      grid-template-columns: minmax(0, 1fr); grid-template-rows: auto auto auto minmax(0, 1fr) auto;
      grid-template-areas: "head" "nav" "sample" "content" "foot"; padding-top: env(safe-area-inset-top);
    }
    .head, nav, .search { background: none; }
    .head { padding: 8px 6px 0 16px; }
    h2 { font-size: 1.75rem; line-height: 1.3; }
    .head .icon-button { display: grid; place-items: center; width: 44px; height: 44px; color: var(--fg); }
    .head .icon-button svg { width: 24px; height: 24px; }
    .search { display: none; }
    .searching { grid-template-areas: "search" "nav" "sample" "content" "foot"; }
    .searching .head, .searching nav { display: none; }
    .searching .search { display: flex; align-items: center; gap: 8px; padding: 10px 8px 10px 16px; }
    .search input { min-height: 44px; border-radius: 12px; }
    .cancel { display: block; min-height: 44px; border: 0; }
    nav { flex-direction: row; gap: 18px; padding: 0 16px; overflow-x: auto; border-bottom: 1px solid var(--line); scrollbar-width: none; }
    nav button { flex-shrink: 0; min-height: 44px; padding: 0; border-bottom: 2px solid transparent; border-radius: 0; }
    nav .on { border-bottom-color: var(--accent); background: none; }
    .sample { padding: 14px 16px; border: 0; border-bottom: 1px solid var(--line); }
    .content, .frame:not(:has(.sample)) .content { grid-column: 1; padding: 6px 16px 24px; border: 0; }
    .frame:not(.searching) h3 { display: none; }
    h3 { margin: 12px 0 0; color: var(--muted); font-size: var(--smaller); }
    .row { min-height: 52px; }
    .row:has(:global(.segmented)) { flex-wrap: wrap; padding: 8px 0; }
    .foot { flex-wrap: wrap; gap: 8px; padding: 10px 16px calc(10px + env(safe-area-inset-bottom)); }
    .foot button { min-height: 44px; }
    .foot .muted { display: none; }
  }
</style>
