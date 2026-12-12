<script lang="ts">
  import { afterNavigate } from "$app/navigation";
  import { resolve } from "$app/paths";
  import { page } from "$app/state";
  import { commit, repo } from "#lib/repo.ts";

  const links = [
    { href: resolve("/docs"), label: "Docs", match: (id: string) => id === "/docs" || id === "/docs/[slug]" },
    {
      href: resolve("/docs/architecture"),
      label: "Architecture",
      match: (id: string) =>
        id.startsWith("/docs/architecture") || ["/docs/map", "/docs/machine", "/docs/protocol"].includes(id),
    },
    { href: resolve("/docs/benchmarks"), label: "Benchmarks", match: (id: string) => id === "/docs/benchmarks" },
    { href: resolve("/docs/changes"), label: "Changes", match: (id: string) => id.startsWith("/docs/changes") },
  ];

  let { children } = $props();
  let menuOpen = $state(false);

  afterNavigate(() => {
    menuOpen = false;
  });
</script>

<header>
  <a class="title" href={resolve("/")}>jig</a>
  <nav id="site-nav" class:open={menuOpen}>
    {#each links as link (link.href)}
      <a href={link.href} aria-current={link.match(page.route.id ?? "") ? "page" : undefined}>{link.label}</a>
    {/each}
  </nav>
  <span class="built">
    built at <a href={commit === "master" ? `${repo}/tree/master` : `${repo}/commit/${commit}`}><code>{commit.slice(0, 8)}</code></a>
    · <a href="{repo}/tree/master">master</a>
  </span>
  <button
    class="menu icon"
    aria-label="Menu"
    aria-controls="site-nav"
    aria-expanded={menuOpen}
    onclick={() => (menuOpen = !menuOpen)}
  >
    <svg width="18" height="18" viewBox="0 0 18 18" aria-hidden="true">
      <path d="M2 4.5h14M2 9h14M2 13.5h14" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" />
    </svg>
  </button>
</header>

<main>
  {@render children()}
</main>

<style>
  :global(:root) {
    --bg: #fbfaf7;
    --fg: #1d1c1a;
    --muted: #6d6a63;
    --line: #dedad2;
    --panel: #ffffff;
    --accent: #2f5fd0;
    --warn: #c47a12;
    --in: #2f9a7a;
    --node: #f2efe8;
    color-scheme: light dark;
    font-family: ui-sans-serif, system-ui, -apple-system, "Segoe UI", sans-serif;
    font-size: 15px;
    line-height: 1.5;
    background: var(--bg);
    color: var(--fg);
  }

  @media (prefers-color-scheme: dark) {
    :global(.shiki),
    :global(.shiki span) {
      color: var(--shiki-dark) !important;
    }

    :global(:root) {
      --bg: #151513;
      --fg: #e9e6df;
      --muted: #9a968d;
      --line: #34322d;
      --panel: #1d1c19;
      --accent: #7ea1ff;
      --warn: #e6a243;
      --in: #5cc9a7;
      --node: #24231f;
    }
  }

  :global(body) {
    margin: 0;
  }

  :global(a) {
    color: var(--accent);
    text-decoration: none;
  }

  :global(a:hover) {
    text-decoration: underline;
  }

  :global(:where(button)) {
    font: inherit;
    color: var(--fg);
    background: var(--panel);
    border: 1px solid var(--line);
    border-radius: 6px;
    padding: 0.3rem 0.8rem;
    cursor: pointer;
    transition:
      background-color 0.12s,
      border-color 0.12s;
  }

  :global(:where(button:hover:not(:disabled))) {
    border-color: var(--accent);
    background: color-mix(in srgb, var(--accent) 10%, var(--panel));
  }

  :global(:where(button:focus-visible)) {
    outline: 2px solid var(--accent);
    outline-offset: 1px;
  }

  :global(:where(button:disabled)) {
    color: var(--muted);
    cursor: default;
  }

  :global(:where(button.icon)) {
    display: inline-flex;
    align-items: center;
    justify-content: center;
    padding: 0.45rem 0.75rem;
  }

  :global(code) {
    font-family: ui-monospace, "SF Mono", Menlo, monospace;
    font-size: 0.9em;
  }

  :global(.prose) {
    overflow-wrap: break-word;
  }

  :global(.prose h1) {
    font-size: 1.7rem;
    letter-spacing: -0.02em;
    margin: 0.5rem 0 1rem;
  }

  :global(.prose h2) {
    font-size: 1.2rem;
    margin: 2rem 0 0.5rem;
  }

  :global(.prose p),
  :global(.prose li) {
    max-width: 46rem;
  }

  :global(.prose table) {
    display: block;
    overflow-x: auto;
    border-collapse: collapse;
    margin: 1rem 0;
    font-size: 0.9rem;
  }

  :global(.prose th),
  :global(.prose td) {
    text-align: left;
    vertical-align: top;
    padding: 0.4rem 0.75rem 0.4rem 0;
    border-bottom: 1px solid var(--line);
  }

  :global(.prose th) {
    color: var(--muted);
    font-weight: 600;
  }

  :global(.prose code) {
    background: var(--node);
    border-radius: 4px;
    padding: 0.05em 0.3em;
  }

  :global(.prose a code) {
    color: var(--accent);
  }

  :global(.prose pre) {
    overflow-x: auto;
    margin: 1rem 0;
    padding: 0.75rem 1rem;
    border: 1px solid var(--line);
    border-radius: 6px;
    background: var(--node);
    font-size: 0.85rem;
    line-height: 1.5;
  }

  :global(.prose pre.shiki) {
    background: var(--node) !important;
  }

  :global(.prose pre code) {
    background: none;
    padding: 0;
    font-size: inherit;
  }

  :global(.prose blockquote) {
    margin: 1rem 0;
    padding-left: 1rem;
    border-left: 3px solid var(--line);
    color: var(--muted);
  }

  :global(.pager) {
    display: flex;
    justify-content: space-between;
    gap: 1rem;
    margin-top: 3rem;
    padding-top: 1rem;
    border-top: 1px solid var(--line);
  }

  header {
    display: flex;
    flex-wrap: wrap;
    align-items: baseline;
    gap: 0.5rem 1.5rem;
    max-width: 72rem;
    margin: 0 auto;
    padding: 1.25rem 1.5rem 0;
  }

  .title {
    color: var(--fg);
    font-weight: 700;
    font-size: 1.2rem;
    letter-spacing: -0.01em;
  }

  header nav {
    display: flex;
    gap: 1.25rem;
    flex: 1;
  }

  header nav a {
    color: var(--muted);
  }

  header nav a[aria-current="page"] {
    color: var(--fg);
    font-weight: 600;
  }

  .built {
    color: var(--muted);
    font-size: 0.85rem;
  }

  .menu {
    display: none;
  }

  main {
    max-width: var(--page-width, 72rem);
    margin: 0 auto 0 max(0px, (100% - 75rem) / 2);
    padding: 1rem 1.5rem 3rem;
  }

  @media (max-width: 600px) {
    header {
      align-items: center;
      padding: 1rem 1rem 0;
    }

    header nav {
      display: none;
      order: 1;
      flex-basis: 100%;
      flex-direction: column;
      gap: 0;
    }

    header nav.open {
      display: flex;
    }

    header nav a {
      padding: 0.6rem 0;
      border-bottom: 1px solid var(--line);
    }

    .built {
      margin-left: auto;
    }

    .menu {
      display: inline-flex;
      padding: 0.4rem 0.5rem;
    }

    main {
      padding: 1rem 1rem 3rem;
    }
  }
</style>
