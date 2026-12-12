<script lang="ts">
  import { resolve } from "$app/paths";
  import { repo } from "#lib/repo.ts";

  const points = [
    {
      title: "Any UI",
      text: "The core runs without a screen and speaks a protocol. Jig ships a terminal UI and a web UI, and any client can attach to a running session.",
    },
    {
      title: "Extend it with Lua",
      text: "Add tools, hooks, key bindings, and agents in Lua. Configure Jig and load extensions from init.lua.",
    },
    {
      title: "Small and fast",
      text: "Jig is written in Zig. It keeps memory and CPU use low, and the benchmarks track both for every commit.",
    },
    {
      title: "Sessions survive restarts",
      text: "Each session is journaled to disk. Restart Jig and continue where you stopped.",
    },
  ];
</script>

<svelte:head>
  <title>jig</title>
</svelte:head>

<section class="hero">
  <h1>jig</h1>
  <p class="lede">An extensible agent harness with a small core and any UI you like.</p>
  <p class="actions">
    <a class="primary" href={resolve("/docs/[slug]", { slug: "getting-started" })}>Get started</a>
    <a href={resolve("/docs")}>Documentation</a>
    <a href={resolve("/docs/architecture")}>Architecture</a>
    <a href={repo}>Source</a>
  </p>
</section>

<section class="points">
  {#each points as point (point.title)}
    <div>
      <h2>{point.title}</h2>
      <p>{point.text}</p>
    </div>
  {/each}
</section>

<style>
  .hero {
    max-width: 40rem;
    margin: 4rem auto 3rem;
    text-align: center;
  }

  h1 {
    margin: 0;
    font-size: 3rem;
    letter-spacing: -0.02em;
  }

  .lede {
    margin: 0.75rem 0 1.5rem;
    color: var(--muted);
    font-size: 1.2rem;
  }

  .actions {
    display: flex;
    flex-wrap: wrap;
    justify-content: center;
    gap: 0.6rem;
  }

  .actions a {
    padding: 0.45rem 1rem;
    border: 1px solid var(--line);
    border-radius: 6px;
    color: inherit;
    text-decoration: none;
  }

  .actions a:hover {
    border-color: var(--accent);
  }

  .actions .primary {
    background: var(--accent);
    border-color: var(--accent);
    color: var(--bg);
  }

  .points {
    display: grid;
    grid-template-columns: repeat(2, minmax(0, 1fr));
    gap: 1.5rem 2.5rem;
    max-width: 44rem;
    margin: 0 auto 4rem;
  }

  @media (max-width: 600px) {
    .points {
      grid-template-columns: minmax(0, 1fr);
    }
  }

  .points h2 {
    margin: 0 0 0.3rem;
    font-size: 1rem;
  }

  .points p {
    margin: 0;
    color: var(--muted);
  }
</style>
