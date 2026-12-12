<script lang="ts">
  import { onMount } from "svelte";
  import { escapeHtml, highlightLines } from "../render.ts";
  import Markdown from "../transcript/Markdown.svelte";
  import { docLink, exactHeading, headingId, pagesOf, search, sectionsOf, type Page, type Section } from "./docs.ts";

  const params = new URLSearchParams(location.search);
  const slug = params.get("p") ?? (params.has("f") ? null : "index");
  const file = params.get("f");

  let query = $state(params.get("q") ?? "");
  let pages: Page[] = $state([]);
  let sections: Section[] = $state([]);
  let html = $state("");
  let failed = $state("");

  const hits = $derived(search(sections, query));
  const headings = $derived(sections.filter((s) => s.page === slug).slice(1));

  const md = markdownit({
    html: false,
    linkify: true,
    highlight(code, lang) {
      const lines = highlightLines(code.replace(/\n$/, ""), lang);
      return lines ? `<pre class="block code">${lines.join("\n")}</pre>` : "";
    },
  });
  md.renderer.rules.heading_open = (tokens, index, options, env, self) => {
    const used = (env as { used: Map<string, number> }).used;
    tokens[index].attrSet("id", headingId(tokens[index + 1].content, used));
    return self.renderToken(tokens, index, options);
  };
  md.renderer.rules.link_open = (tokens, index, options, _env, self) => {
    const token = tokens[index];
    const href = docLink(token.attrGet("href") ?? "");
    token.attrSet("href", href);
    if (/^[a-z]+:/i.test(href)) token.attrSet("target", "_blank");
    return self.renderToken(tokens, index, options);
  };

  function render(text: string) {
    const env = { used: new Map<string, number>() };
    return md.renderer.render(md.parse(text, env), md.options, env);
  }

  async function fetchText(path: string) {
    const response = await fetch(`doc/${path}`);
    if (!response.ok) throw new Error(`${path}: ${response.status}`);
    return response.text();
  }

  function look() {
    let saved: { theme?: string; scheme?: string } = {};
    try {
      saved = JSON.parse(localStorage.getItem("jig.web.look") ?? "{}");
    } catch {}
    document.body.dataset.theme = saved.theme ?? "neutral";
    const dark = saved.scheme === "dark" || (saved.scheme !== "light" && matchMedia("(prefers-color-scheme: dark)").matches);
    document.body.classList.toggle("dark", dark);
  }

  function open(event: SubmitEvent) {
    event.preventDefault();
    const top = hits[0];
    if (top) location.href = `?p=${top.section.page}#${top.section.id}`;
  }

  onMount(async () => {
    look();
    try {
      const index = await fetchText("index.md");
      pages = pagesOf(index);
      const texts = await Promise.all(pages.map((page) => fetchText(`${page.slug}.md`)));
      sections = [...sectionsOf("index", index), ...pages.flatMap((page, i) => sectionsOf(page.slug, texts[i]))];
      if (query && !params.has("p")) {
        const exact = exactHeading(sections, query);
        if (exact) location.replace(`?p=${exact.page}#${exact.id}`);
      }
      if (file) {
        const text = await fetchText(file);
        const lines = highlightLines(text, file.split(".").pop() ?? "");
        html = `<h1>${escapeHtml(file)}</h1><pre class="block code">${lines?.join("\n") ?? escapeHtml(text)}</pre>`;
      } else {
        html = render(slug === "index" ? index : texts[pages.findIndex((page) => page.slug === slug)] ?? "");
        document.title = `${sections.find((s) => s.page === slug)?.heading ?? "jig"} · jig docs`;
      }
      await Promise.resolve();
      if (location.hash) document.getElementById(decodeURIComponent(location.hash.slice(1)))?.scrollIntoView();
    } catch (error) {
      failed = String(error);
    }
  });
</script>

<nav class="side">
  <form onsubmit={open}>
    <input type="search" placeholder="Search the docs" aria-label="Search the docs" bind:value={query} />
  </form>
  <ol>
    <li class:current={slug === "index"}><a href="?p=index">Overview</a></li>
    {#each pages as page (page.slug)}
      <li class:current={slug === page.slug}>
        <a href="?p={page.slug}">{page.title}</a>
        {#if slug === page.slug && headings.length > 0}
          <ol class="headings">
            {#each headings as heading (heading.id)}<li><a href="#{heading.id}">{heading.heading}</a></li>{/each}
          </ol>
        {/if}
      </li>
    {/each}
  </ol>
</nav>

<main>
  {#if failed}
    <p class="error">Cannot load the docs: {failed}</p>
  {:else if query.trim()}
    <h1>Results for “{query.trim()}”</h1>
    {#each hits as hit (`${hit.section.page}#${hit.section.id}`)}
      <a class="hit" href="?p={hit.section.page}#{hit.section.id}">
        <span class="where">{hit.section.pageTitle} › {hit.section.heading}</span>
        <span class="excerpt">{hit.excerpt}</span>
      </a>
    {:else}
      <p class="muted">No section mentions every word.</p>
    {/each}
  {:else}
    <Markdown {html} />
  {/if}
</main>

<style>
  :global(body) { height: auto; min-height: 100dvh; }
  .side {
    position: sticky; top: 0; align-self: flex-start; width: 16rem; flex: none; max-height: 100dvh; overflow-y: auto;
    padding: 1rem; border-right: 1px solid var(--line); font-size: var(--small);
  }
  .side input { width: 100%; margin-bottom: .8rem; }
  ol { list-style: none; margin: 0; padding: 0; }
  li { padding: .15rem 0; }
  li a { color: var(--muted); text-decoration: none; }
  .current > a { color: var(--fg); font-weight: 600; }
  .headings { margin: .2rem 0 .3rem .6rem; padding-left: .6rem; border-left: 1px solid var(--line); }
  main { flex: 1; min-width: 0; max-width: 52rem; padding: 1.5rem 2rem 4rem; }
  .hit { display: block; padding: .6rem 0; border-bottom: 1px solid var(--line); color: inherit; text-decoration: none; }
  .hit:hover .where { text-decoration: underline; }
  .where { display: block; color: var(--accent); font-weight: 600; }
  .excerpt { display: block; color: var(--muted); font-size: var(--small); }
  @media (max-width: 700px) {
    :global(body) { flex-direction: column; }
    .side { position: static; width: auto; max-height: none; border-right: 0; border-bottom: 1px solid var(--line); }
    main { padding: 1rem; }
  }
</style>
