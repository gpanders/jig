<script lang="ts">
  import { onMount } from "svelte";
  import DirPicker from "./header/DirPicker.svelte";
  import Header from "./header/Header.svelte";
  import Palette from "./header/Palette.svelte";
  import SessionInfo from "./header/SessionInfo.svelte";
  import Settings from "./header/Settings.svelte";
  import { rootId } from "./ids.ts";
  import { blockedLabel } from "./live.ts";
  import type { LiveStatus } from "./protocol.ts";
  import Sidebar from "./sidebar/Sidebar.svelte";
  import { connectSidebar, narrow, sidebar } from "./sidebar/store.svelte.ts";
  import Split from "./Split.svelte";
  import { app, small, startsOpen } from "./state.svelte.ts";
  import { focusedConnection, openSession, showInHash, showSidebar, split, start, unloadSession, view, workspace } from "./stream.ts";
  import TabBar from "./TabBar.svelte";

  const dark = matchMedia("(prefers-color-scheme: dark)");
  let systemDark = $state(dark.matches);

  sidebar.open = startsOpen();

  connectSidebar({
    open: openSession,
    unload: unloadSession,
    openDirPicker: () => (app.dirPickerOpen = true),
    view,
    split,
    show: showSidebar,
    resize(width, done) {
      if (done) app.look.sidebarWidth = width;
      else document.body.style.setProperty("--sidebar-width", `${width}px`);
    },
    fail: (text) => focusedConnection()?.note("err", text),
  });

  $effect(() => {
    const body = document.body;
    body.dataset.theme = app.look.theme;
    body.dataset.font = app.look.font;
    body.classList.toggle("dark", app.look.scheme === "dark" || (app.look.scheme === "system" && systemDark));
    body.style.setProperty("--sidebar-width", `${app.look.sidebarWidth}px`);
    localStorage.setItem("jig.web.look", JSON.stringify(app.look));
  });

  $effect(() => {
    const connection = focusedConnection();
    sidebar.cwd = connection?.session?.cwd ?? "";
    sidebar.current = connection?.session?.id ?? "";
    const agent = workspace.focused?.agent ?? "";
    sidebar.viewing = connection && agent && rootId(agent) !== connection.root ? agent : null;
    sidebar.agents = connection ? [...connection.agents.values()] : [];
    sidebar.busyAgents = new Set(
      connection ? [...connection.jobs.values()].filter((job) => !job.status).map((job) => rootId(job.agent)) : [],
    );
  });

  $effect(() => {
    const overrides: Record<string, LiveStatus> = {};
    for (const [id, connection] of workspace.connections) {
      if (!id) continue;
      let reason: import("./protocol.ts").StatusReason | null = null;
      for (const feed of connection.feeds.values()) {
        if (feed.status?.blocked) {
          reason = feed.status.blocked;
          break;
        }
      }
      if (!reason) {
        for (const agent of connection.agents.values()) {
          if (agent.status.blocked) {
            reason = agent.status.blocked;
            break;
          }
        }
      }
      if (reason || connection.dialogs.length > 0) {
        overrides[id] = { state: "blocked", activity: blockedLabel(reason) };
      }
    }
    sidebar.liveOverrides = overrides;
  });

  $effect(() => {
    workspace.save();
  });

  $effect(() => {
    if (focusedConnection()?.session) showInHash(workspace.focused?.agent ?? "");
  });

  onMount(() => {
    const scheme = () => (systemDark = dark.matches);
    const resize = () => showSidebar(startsOpen());
    dark.addEventListener("change", scheme);
    narrow.addEventListener("change", resize);
    start();
    return () => {
      dark.removeEventListener("change", scheme);
      narrow.removeEventListener("change", resize);
    };
  });

</script>

{#if sidebar.open}<Sidebar />{/if}
<div class="main">
  <Header />
  <Settings />
  <Palette />
  <DirPicker />
  <SessionInfo />
  <TabBar />
  <div class="tabs">
    {#each workspace.layout.tabs as tab, index (tab)}
      <div class="tab" class:zooming={tab.zoomed || small.current} inert={index !== workspace.layout.current}>
        <Split node={tab.root} {tab} />
      </div>
    {/each}
  </div>
</div>

<style>
  .main { flex: 1; min-width: 0; display: flex; flex-direction: column; position: relative; }
  .tabs { flex: 1; min-height: 0; position: relative; }
  .tab { position: absolute; inset: 0; display: flex; }
  .tab[inert] { visibility: hidden; }
</style>
