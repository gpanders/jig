<script lang="ts">
  import { resolve } from "$app/paths";
  import { commit, repo } from "#lib/repo.ts";

  let { children } = $props();
</script>

<header>
  <a class="title" href={resolve("/")}>jig</a>
  <span class="built">
    built at <a href={commit === "master" ? `${repo}/tree/master` : `${repo}/commit/${commit}`}><code>{commit.slice(0, 8)}</code></a>
    · <a href="{repo}/tree/master">master</a>
  </span>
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

  :global(code) {
    font-family: ui-monospace, "SF Mono", Menlo, monospace;
    font-size: 0.9em;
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

  header {
    display: flex;
    align-items: baseline;
    justify-content: space-between;
    gap: 1rem;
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

  .built {
    color: var(--muted);
    font-size: 0.85rem;
  }

  main {
    max-width: 72rem;
    margin: 0 auto;
    padding: 1rem 1.5rem 3rem;
  }
</style>
