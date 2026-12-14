<script lang="ts">
  import SidebarPage from "#lib/SidebarPage.svelte";
  import { guideGroups } from "#lib/nav.ts";
  import docs from "$docs";
  import ProtocolExplorer from "#lib/ProtocolExplorer.svelte";
  import schema from "$protocol";

  type NumberRange = { integer: boolean; signed: boolean; bits: number };
  type Field = {
    name: string;
    doc: string;
    kind: string;
    optional: boolean;
    target: string;
    number: NumberRange | null;
    fields: Field[];
  };

  function numberRange(number: NumberRange | null): string {
    if (!number) return "";
    if (!number.integer) return `${number.bits}-bit floating point`;
    return `${number.signed ? "signed" : "unsigned"} ${number.bits}-bit integer`;
  }

  const guide = docs.pages.find((page) => page.slug === "protocol")!;
  const results = new Map(schema.results.map((item) => [item.name, item]));
  const sections = [
    { title: "Requests", items: schema.requests },
    { title: "Messages", items: schema.messages },
    { title: "Types", items: schema.types },
    { title: "Errors", items: schema.errors },
  ];
</script>

<svelte:head>
  <title>Protocol · jig</title>
</svelte:head>

{#snippet description(text: string)}
  {#each text.split("`") as part, index}
    {#if index % 2}<code>{part}</code>{:else}{part}{/if}
  {/each}
{/snippet}

{#snippet shape(item: Field)}
  {#if item.kind === "reference"}
    <a href="#Types-{item.target}"><code>{item.target}</code></a>
  {:else if item.kind === "nullable"}
    {@render shape(item.fields[0])} or <code>null</code>
  {:else if item.kind === "array" || item.kind === "map"}
    {item.kind === "array" ? "array of" : "object with string keys and values of type"} {@render shape(item.fields[0])}
  {:else if item.kind === "enumeration"}
    {#each item.fields as field, i}
      {i ? ", " : ""}<code>"{field.name}"</code>
    {/each}
    {#each item.fields.filter((f) => f.doc) as field}
      <div><code>{field.name}</code> {@render description(field.doc)}</div>
    {/each}
  {:else if item.kind === "object" || item.kind === "variant"}
    {item.kind === "variant" ? "Object with exactly one of these keys" : "Object"}
    <dl>
      {#each item.fields as field (field.name)}
        <dt><code>{field.name}{field.optional ? "?" : ""}</code>
          {#if field.kind === "none"}<code>{"{}"}</code>{:else}{@render shape(field)}{/if}
        </dt>
        <dd>{@render description(field.doc)}</dd>
      {/each}
    </dl>
  {:else if item.kind === "number"}
    <code>number</code> ({numberRange(item.number)})
  {:else}
    <code>{item.kind === "json" ? "any JSON value" : item.kind}</code>
  {/if}
{/snippet}

<SidebarPage groups={guideGroups("protocol")}>
  <article class="prose">
    {@html guide.html}
    <h2>Example conversations</h2>
    <p>Step through recorded traffic from a core with a fake model. Select a line to inspect its JSON.</p>
  </article>
  <ProtocolExplorer />

  <article class="prose reference">
    <h2>Wire reference</h2>
    <p>
      A question mark marks a field you can omit. Use <code>null</code> only where the type permits it.
    </p>
    <nav>{#each sections as section}<a href="#{section.title}">{section.title}</a>{/each}</nav>
    {#each sections as { title, items } (title)}
      <h2 id={title}>{title}</h2>
      <nav>{#each items as item}<a href="#{title}-{item.name}"><code>{item.name}</code></a>{/each}</nav>
      {#each items as item (item.name)}
        <h3 id="{title}-{item.name}"><code>{item.name}</code></h3>
        {#if item.doc}<p>{@render description(item.doc)}</p>{/if}
        {#if title === "Types"}
          {@render shape(item)}
        {:else if title !== "Errors"}
          <strong>Params</strong>
          {#if item.kind === "none"}Omit <code>params</code>.{:else}{@render shape(item)}{/if}
          {#if title === "Requests"}
            {@const result = results.get(item.name)!}
            <p><strong>Result</strong> {#if result.kind === "none"}<code>null</code>{:else}{@render shape(result)}{/if}</p>
            <p>{@render description(result.doc)}</p>
          {/if}
        {/if}
      {/each}
    {/each}
  </article>
</SidebarPage>

<style>
  .reference { margin-top: 3rem; overflow-wrap: anywhere; }
  nav { display: flex; flex-wrap: wrap; gap: 0.4rem 1rem; }
  dt { margin-top: 0.6rem; }
  dd { margin: 0.1rem 0 0 1rem; }
  h3 { border-top: 1px solid color-mix(in srgb, currentColor 15%, transparent); padding-top: 1rem; }
</style>
