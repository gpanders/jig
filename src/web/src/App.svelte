<script lang="ts">
  import { onMount } from "svelte";
  import { connectSidebar, narrow, sidebar } from "./sidebar/store.svelte.ts";
  import Sidebar from "./sidebar/Sidebar.svelte";
  import { openSession, showSidebar, start, view } from "./connection.ts";
  import Footer from "./footer/Footer.svelte";
  import DirPicker from "./header/DirPicker.svelte";
  import Header from "./header/Header.svelte";
  import Palette from "./header/Palette.svelte";
  import Settings from "./header/Settings.svelte";
  import { app, startsOpen } from "./state.svelte.ts";
  import Transcript from "./transcript/Transcript.svelte";
  import * as transcript from "./transcript/model.svelte.ts";

  const dark = matchMedia("(prefers-color-scheme: dark)");
  let systemDark = $state(dark.matches);

  sidebar.open = startsOpen();

  connectSidebar({
    open: openSession,
    openDirPicker: () => (app.dirPickerOpen = true),
    view,
    show: showSidebar,
    resize(width, done) {
      if (done) app.look.sidebarWidth = width;
      else document.body.style.setProperty("--sidebar-width", `${width}px`);
    },
    fail: (text) => transcript.note("err", text),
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
    sidebar.cwd = app.session?.cwd ?? "";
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
  <Transcript />
  <Footer />
</div>

<style>
  .main { flex: 1; min-width: 0; display: flex; flex-direction: column; position: relative; }
</style>
