<script lang="ts">
  import { onMount } from "svelte";
  import DirPicker from "./header/DirPicker.svelte";
  import Header from "./header/Header.svelte";
  import Palette from "./header/Palette.svelte";
  import Settings from "./header/Settings.svelte";
  import { layout } from "./layout.svelte.ts";
  import { Pane } from "./pane.svelte.ts";
  import PaneView from "./PaneView.svelte";
  import Sidebar from "./sidebar/Sidebar.svelte";
  import { connectSidebar, narrow, rootId, sidebar } from "./sidebar/store.svelte.ts";
  import { app, startsOpen } from "./state.svelte.ts";
  import { connection, openSession, sessionInHash, showSidebar, start, view } from "./stream.ts";

  const dark = matchMedia("(prefers-color-scheme: dark)");
  let systemDark = $state(dark.matches);

  sidebar.open = startsOpen();

  const first = new Pane(connection, sessionInHash() === "new" ? "" : sessionInHash());
  layout.panes = [first];
  layout.focused = first;

  connectSidebar({
    open: openSession,
    openDirPicker: () => (app.dirPickerOpen = true),
    view,
    show: showSidebar,
    resize(width, done) {
      if (done) app.look.sidebarWidth = width;
      else document.body.style.setProperty("--sidebar-width", `${width}px`);
    },
    fail: (text) => connection.note("err", text),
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
    sidebar.cwd = connection.session?.cwd ?? "";
    sidebar.current = connection.session?.id ?? "";
    const agent = layout.focused?.agent ?? "";
    sidebar.viewing = agent && rootId(agent) !== connection.root ? agent : null;
    sidebar.agents = [...connection.agents.values()];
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
  {#each layout.panes as pane (pane.id)}<PaneView {pane} />{/each}
</div>

<style>
  .main { flex: 1; min-width: 0; display: flex; flex-direction: column; position: relative; }
</style>
