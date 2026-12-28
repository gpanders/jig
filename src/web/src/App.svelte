<script lang="ts">
  import { onMount } from "svelte";
  import DirPicker from "./header/DirPicker.svelte";
  import Header from "./header/Header.svelte";
  import Palette from "./header/Palette.svelte";
  import Refused from "./Refused.svelte";
  import SessionInfo from "./header/SessionInfo.svelte";
  import Settings from "./settings/Settings.svelte";
  import { needsParamPrompt } from "./header/actionParams.ts";
  import { closeSearch } from "./Search.svelte";
  import { search } from "./search.svelte.ts";
  import { rootId } from "./ids.ts";
  import { findBinding, type KeyBinding } from "./keys.ts";
  import type { LiveStatus } from "$proxy";
  import { listShown, startScreens } from "./screens.ts";
  import Home from "./sidebar/Home.svelte";
  import Sidebar from "./sidebar/Sidebar.svelte";
  import { connectSidebar, markRead, narrow, sidebar, type SessionAgentInfo } from "./sidebar/store.svelte.ts";
  import Panes from "./Panes.svelte";
  import { readRoleColors } from "./render.ts";
  import { app, small, startsOpen } from "./state.svelte.ts";
  import { focusedConnection, newTab, openSession, report, showInHash, showSidebar, split, start, unloadSession, view, workspace } from "./stream.ts";
  import TabBar from "./TabBar.svelte";

  let pageVisible = $state(!document.hidden);

  sidebar.open = startsOpen();

  connectSidebar({
    open: openSession,
    unload: unloadSession,
    openDirPicker: () => (app.dirPickerOpen = true),
    view,
    split,
    newTab,
    isVisible: (id) => !listShown() && workspace.visibleSessions().has(id),
    show: showSidebar,
    resize(width, done) {
      if (done) app.look.sidebarWidth = width;
      else document.body.style.setProperty("--sidebar-width", `${width}px`);
    },
    fail: report,
  });

  $effect(() => {
    const body = document.body;
    const { theme, font, width } = app.options;
    body.dataset.theme = theme;
    body.dataset.width = width;
    body.classList.toggle("dark", app.dark);
    const family = (name: string, rest: string) => (name === "system" ? null : `"${name}", ${rest}`);
    body.style.setProperty("--sans", family(font.interface, "system-ui, sans-serif"));
    body.style.setProperty("--reply-font", family(font.reply, "var(--sans)"));
    body.style.setProperty("--mono", family(font.code, "ui-monospace, monospace"));
    body.style.setProperty("--reply-size", `${font.size / 16}rem`);
    body.style.setProperty("--sidebar-width", `${app.look.sidebarWidth}px`);
    localStorage.setItem("jig.web.look", JSON.stringify(app.look));
  });

  $effect(() => {
    void app.options.theme;
    app.colors = { theme_mode: app.dark ? "dark" : "light", roles: readRoleColors() };
  });

  $effect(() => {
    const connection = focusedConnection();
    sidebar.cwd = connection?.session?.cwd ?? "";
    sidebar.current = connection?.session?.id ?? "";
    const agent = workspace.focused?.agent ?? "";
    sidebar.viewing = connection && agent && rootId(agent) !== connection.root ? agent : null;
  });

  $effect(() => {
    const bySession: Record<string, SessionAgentInfo> = {};
    for (const [id, connection] of workspace.connections) {
      if (!id) continue;
      const busyAgents = new Map<string, number>();
      for (const job of connection.jobs.values()) {
        const agent = rootId(job.agent);
        if (!job.status) busyAgents.set(agent, (busyAgents.get(agent) ?? 0) + 1);
      }
      bySession[id] = {
        agents: [...connection.agents.values()],
        turnOf: (agent) => connection.turn(agent),
        busyAgents,
      };
    }
    sidebar.sessionAgents = bySession;
  });

  $effect(() => {
    const overrides: Record<string, LiveStatus> = {};
    for (const [id, connection] of workspace.connections) {
      if (!id) continue;
      const dialog = connection.dialogs[0];
      if (dialog) overrides[id] = { state: "blocked", activity: dialog.activity, jobs: 0 };
    }
    sidebar.liveOverrides = overrides;
  });

  $effect(() => {
    if (!pageVisible || listShown()) return;
    for (const agent of workspace.visibleAgents()) markRead(agent);
  });

  $effect(() => {
    workspace.save();
  });

  $effect(() => {
    if (!listShown() && focusedConnection()?.session) showInHash(workspace.focused?.agent ?? "");
  });

  onMount(() => {
    const resize = () => (narrow.matches ? startScreens(true) : showSidebar(startsOpen()));
    const visibility = () => {
      pageVisible = !document.hidden;
    };
    const focus = () => {
      if (!document.hidden) {
        pageVisible = true;
        if (listShown()) return;
        for (const agent of workspace.visibleAgents()) markRead(agent);
      }
    };
    narrow.addEventListener("change", resize);
    document.addEventListener("visibilitychange", visibility);
    window.addEventListener("focus", focus);
    start();
    return () => {
      narrow.removeEventListener("change", resize);
      document.removeEventListener("visibilitychange", visibility);
      window.removeEventListener("focus", focus);
    };
  });

  function canRun({ action }: KeyBinding): boolean {
    if (action === "web.command_palette") return true;
    const pane = workspace.focused;
    if (!pane || listShown() || document.querySelector("dialog:modal")) return false;
    if (action === "web.search") return pane.surface == null;
    if (action === "web.prev_prompt") return pane.jumpToPrompt !== null;
    if (action === "web.next_prompt") return pane.jumpToPrompt !== null && !pane.pinned;
    return action === "web.record" ? pane.toggleVoice !== null : (pane.feed?.available.has(action!) ?? false);
  }

  function runBinding({ action, args = {} }: KeyBinding) {
    const pane = workspace.focused;
    if (action === "web.command_palette") {
      app.paletteOpen = !app.paletteOpen;
    } else if (action === "web.search") {
      search.toggle();
    } else if (action === "web.record") {
      pane?.toggleVoice?.();
    } else if (action === "web.prev_prompt") {
      pane?.jumpToPrompt?.("previous");
    } else if (action === "web.next_prompt") {
      pane?.jumpToPrompt?.("next");
    } else {
      const available = pane?.feed.available.get(action!);
      if (available && needsParamPrompt(available.params, true, args)) {
        app.paletteAction = { action: available, args };
        app.paletteOpen = true;
      } else {
        pane?.run(action!, args);
      }
    }
  }

  function keydown(event: KeyboardEvent) {
    if (event.defaultPrevented || event.isComposing || sidebar.refused) return;
    if (search.open && (event.key === "F3" || event.key === "Escape") && !document.querySelector("dialog:modal")) {
      event.preventDefault();
      if (event.key === "Escape") closeSearch();
      else if (event.shiftKey) search.step("newer");
      else search.next();
      return;
    }
    const { target } = event;
    const typing = target instanceof HTMLElement && (target.isContentEditable || target.matches("input, textarea, select"));
    const binding = findBinding(app.options.keys, event, canRun, typing);
    if (!binding) return;
    event.preventDefault();
    if (!event.repeat) runBinding(binding);
  }
</script>

<svelte:document onkeydown={keydown} />

{#if sidebar.refused}
  <Refused />
{:else}
  {#if listShown()}<Home />{:else if sidebar.open}<Sidebar />{/if}
  <Settings />
  <Palette />
  <DirPicker />
  <SessionInfo />
  <div class="main" inert={listShown()}>
    <Header />
    {#if !small.current}<TabBar />{/if}
    <div class="tabs">
      <Panes />
    </div>
  </div>
{/if}

<style>
  .main { flex: 1; min-width: 0; display: flex; flex-direction: column; position: relative; }
  .tabs { flex: 1; min-height: 0; position: relative; }
  :global(html[data-screen])::view-transition-old(root),
  :global(html[data-screen])::view-transition-new(root) {
    animation: .28s cubic-bezier(.2, .8, .2, 1) both; mix-blend-mode: normal;
  }
  :global(html[data-screen="forward"])::view-transition-new(root) { animation-name: from-right; }
  :global(html[data-screen="forward"])::view-transition-old(root) { animation-name: to-left; }
  :global(html[data-screen="back"])::view-transition-new(root) { animation-name: from-left; }
  :global(html[data-screen="back"])::view-transition-old(root) { animation-name: to-right; z-index: 1; }
  @keyframes -global-from-right { from { transform: translateX(100%); } }
  @keyframes -global-to-left { to { transform: translateX(-30%); } }
  @keyframes -global-from-left { from { transform: translateX(-30%); } }
  @keyframes -global-to-right { to { transform: translateX(100%); } }
</style>
