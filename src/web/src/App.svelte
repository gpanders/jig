<script lang="ts">
  import { onMount } from "svelte";
  import { connectSidebar, narrow, sidebar } from "./sidebar/store.svelte.ts";
  import Sidebar from "./sidebar/Sidebar.svelte";
  import { openSession, showSidebar, start, view } from "./connection.ts";
  import Footer from "./footer/Footer.svelte";
  import Header from "./header/Header.svelte";
  import Palette from "./header/Palette.svelte";
  import Settings from "./header/Settings.svelte";
  import { app, startsOpen } from "./state.svelte.ts";
  import Transcript from "./transcript/Transcript.svelte";
  import * as transcript from "./transcript/transcript.ts";

  const dark = matchMedia("(prefers-color-scheme: dark)");
  let systemDark = $state(dark.matches);

  sidebar.open = startsOpen();

  connectSidebar({
    open: openSession,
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
    body.classList.toggle("no-sidebar", !sidebar.open);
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

  let aside = $state<HTMLElement>();

  function outside(event: MouseEvent) {
    if (sidebar.open && narrow.matches && !aside?.contains(event.target as Node)) showSidebar(false);
  }

</script>

<svelte:document onclick={outside} />

<aside id="sidebar" bind:this={aside}><Sidebar /></aside>
<div id="main">
  <Header />
  <Settings />
  <Palette />
  <Transcript />
  <Footer />
</div>
