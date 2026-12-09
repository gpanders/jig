<script lang="ts">
  import { onDestroy, tick, untrack } from "svelte";
  import facts from "$facts";
  import { recipient, repeated, scenarios, steps, type Entry, type Step } from "./protocol.ts";
  import * as notes from "./protocol-notes.ts";
  import Icon from "./Icon.svelte";

  let { scenario: initial = "prompt", inline = false }: { scenario?: string; inline?: boolean } = $props();

  const traces = import.meta.glob<Entry[]>("../../protocol/traces/*.json", { eager: true, import: "default" });
  const trace = (name: string) => steps(traces[`../../protocol/traces/${name}.json`] ?? []);

  let name = $state(untrack(() => initial));
  let everything = $state(false);
  let shown = $state(1);
  let selected = $state(0);
  let playing = $state(false);
  let list = $state<HTMLOListElement>();
  let timer: ReturnType<typeof setInterval> | undefined;

  const scenario = $derived(scenarios.find((s) => s.name === name) ?? scenarios[0]);
  const all = $derived(trace(scenario.name));
  const visible = $derived(everything ? all : all.filter((s) => !repeated.has(s.method)));
  const extra = $derived(all.filter((s) => repeated.has(s.method)).length);
  const step = $derived(visible[Math.min(selected, visible.length - 1)]);

  function choose(next: string) {
    stop();
    name = next;
    shown = 1;
    selected = 0;
  }

  async function show(count: number) {
    shown = Math.max(1, Math.min(visible.length, count));
    selected = shown - 1;
    await tick();
    const row = list?.children[selected] as HTMLElement | undefined;
    if (list && row) {
      const top = row.offsetTop - list.offsetTop;
      if (top + row.offsetHeight > list.scrollTop + list.clientHeight) list.scrollTop = top + row.offsetHeight - list.clientHeight;
      if (top < list.scrollTop) list.scrollTop = top;
    }
  }

  function stop() {
    clearInterval(timer);
    playing = false;
  }

  function play() {
    if (playing) return stop();
    if (shown >= visible.length) show(1);
    playing = true;
    timer = setInterval(() => {
      if (shown >= visible.length) return stop();
      show(shown + 1);
    }, 700);
  }

  function toggle() {
    const index = step?.index;
    everything = !everything;
    const kept = (everything ? all : all.filter((s) => !repeated.has(s.method))).filter((s) => s.index <= (index ?? 0));
    shown = Math.max(1, kept.length);
    selected = shown - 1;
  }

  onDestroy(stop);

  function label(s: Step) {
    if (s.kind === "response") return `response ${s.line.id}`;
    if (s.kind === "error") return `error ${s.line.id}: ${s.line.error?.code}`;
    if (s.kind === "request") return `${s.method} ${s.line.id}`;
    return s.method;
  }

  const quote = (text: string) => JSON.stringify(text.length > 24 ? `${text.slice(0, 23)}…` : text);

  function gist(s: Step) {
    const params = s.line.params;
    if (typeof params === "string") return s.method === "text_delta" ? quote(params) : "";
    if (!params || typeof params !== "object") return "";
    const p = params as { text?: unknown; state?: unknown; reason?: unknown; name?: unknown; summary?: { text?: unknown } };
    if (s.method === "tool_call") return `${p.name} ${quote(String(p.summary?.text ?? ""))}`;
    if (typeof p.text === "string") return quote(p.text);
    if (typeof p.state === "string") return p.state;
    if (typeof p.reason === "string") return p.reason;
    return "";
  }

  function detail(s: Step) {
    if (s.kind === "request") return notes.requests[s.method] ?? "";
    if (s.kind === "error") return notes.errors[s.line.error?.code ?? ""] ?? "";
    if (s.kind === "response") return `The response to request ${s.line.id}, ${s.method}. ${s.line.result === null ? "The request succeeded and has no result." : "It holds the request's result."}`;
    return notes.messages[s.method]?.text ?? "";
  }

  function source(s: Step) {
    const list = s.kind === "request" ? facts.protocol.requests : s.kind === "message" ? facts.protocol.messages : s.kind === "response" ? facts.protocol.results : facts.protocol.errors;
    const key = s.kind === "error" ? s.line.error?.code : s.method;
    return list.find((v) => v.name === key)?.doc ?? "";
  }

  function heading(s: Step) {
    if (s.kind === "request") return "UI → core · request";
    if (s.kind === "message") return "Core → UI · message";
    return `Core → UI · ${s.kind} to request ${s.line.id}`;
  }

  const lines = (count: number) => Array.from({ length: count }, (_, i) => i);
</script>

<section class="explorer" class:inline>
  <div class="bar">
    <div class="tabs" role="tablist">
      {#each scenarios as s (s.name)}
        <button role="tab" aria-selected={s.name === name} onclick={() => choose(s.name)}>{s.title}</button>
      {/each}
    </div>
    <p class="about">{scenario.text}</p>
  </div>

  <div class="body">
    <div class="sequence">
      <div class="controls">
        <button class="icon" onclick={() => show(shown - 1)} disabled={shown <= 1} title="Step back" aria-label="Step back">
          <Icon name="back" />
        </button>
        <button
          class="icon"
          onclick={play}
          title={playing ? "Pause" : shown >= visible.length ? "Play again" : "Play"}
          aria-label={playing ? "Pause" : shown >= visible.length ? "Play again" : "Play"}
        >
          <Icon name={playing ? "pause" : "play"} />
        </button>
        <button
          class="icon"
          onclick={() => show(shown + 1)}
          disabled={shown >= visible.length}
          title="Step forward"
          aria-label="Step forward"
        >
          <Icon name="forward" />
        </button>
        <button onclick={() => show(visible.length)} disabled={shown >= visible.length}>All</button>
        <span class="count">{shown} of {visible.length}</span>
      </div>
      <div class="ends" aria-hidden="true"><span>UI</span><span>Core</span></div>
      <ol bind:this={list}>
        {#each lines(Math.min(shown, visible.length)) as i (visible[i].index)}
          {@const s = visible[i]}
          <li class="{s.kind} {s.from}" class:selected={i === selected}>
            <button onclick={() => (selected = i)} aria-label="{label(s)}, {heading(s)}">
              <span class="arrow"><span class="name">{label(s)} <span class="gist">{gist(s)}</span></span></span>
            </button>
          </li>
        {/each}
      </ol>
      <label class="every">
        <input type="checkbox" checked={everything} onchange={toggle} />
        Show the {extra} <code>actions</code> and <code>agent_update</code> messages, which repeat state
      </label>
    </div>

    {#if step}
      <aside class="detail">
        <p class="direction">{heading(step)}</p>
        <h3><code>{step.kind === "error" ? step.line.error?.code : step.method}</code></h3>
        <p>{detail(step)}</p>
        <dl>
          <dt>Received by</dt>
          <dd>{recipient(step)}</dd>
          {#if step.kind === "message"}
            <dt>Group</dt>
            <dd>{notes.messages[step.method]?.group}</dd>
          {/if}
          {#if source(step)}
            <dt>Source documentation</dt>
            <dd class="doc">{source(step)}</dd>
          {/if}
        </dl>
        <p class="wire">The line on the connection:</p>
        <pre>{JSON.stringify(step.line, null, 2)}</pre>
      </aside>
    {/if}
  </div>
</section>

<style>
  :global(body:has(main > .explorer:not(.inline))) {
    --page-width: 80rem;
  }

  .explorer {
    --request: var(--accent);
    --response: var(--in);
    --message: var(--muted);
    --error: var(--warn);
  }

  .bar {
    margin-bottom: 1rem;
  }

  .tabs {
    display: flex;
    flex-wrap: wrap;
    gap: 0.4rem;
  }

  [role="tab"][aria-selected="true"] {
    border-color: var(--accent);
    color: var(--accent);
    font-weight: 600;
  }

  .about {
    color: var(--muted);
    margin: 0.6rem 0 0;
  }

  .body {
    display: grid;
    grid-template-columns: minmax(0, 1fr) minmax(0, 1fr);
    gap: 1.5rem;
    align-items: start;
  }

  .inline .body {
    grid-template-columns: minmax(0, 1fr);
    gap: 1rem;
  }

  .ends {
    display: flex;
    justify-content: space-between;
    font-weight: 600;
    font-size: 0.85rem;
  }

  .ends span {
    border: 1px solid var(--line);
    background: var(--node);
    border-radius: 6px;
    padding: 0.15rem 0;
    width: 4rem;
    text-align: center;
  }

  ol {
    list-style: none;
    margin: 0;
    padding: 0.4rem 0;
    position: relative;
    max-height: calc(100vh - 16rem);
    min-height: 6rem;
    overflow-y: auto;
    background:
      linear-gradient(var(--line), var(--line)) 2rem 0 / 1px 100% no-repeat,
      linear-gradient(var(--line), var(--line)) calc(100% - 2rem) 0 / 1px 100% no-repeat;
  }

  .inline ol {
    max-height: 24rem;
  }

  li button {
    display: block;
    width: 100%;
    border: none;
    background: none;
    border-radius: 4px;
    padding: 0.15rem 2rem;
  }

  li.selected button {
    background: color-mix(in srgb, var(--accent) 10%, transparent);
  }

  li button:hover {
    background: color-mix(in srgb, var(--accent) 6%, transparent);
  }

  .arrow {
    --color: var(--message);
    display: block;
    position: relative;
    border-bottom: 2px solid var(--color);
    padding-bottom: 0.1rem;
    font-size: 0.85rem;
  }

  .message .arrow {
    border-bottom-style: dashed;
    border-bottom-width: 1.5px;
  }

  .request .arrow {
    --color: var(--request);
  }

  .response .arrow {
    --color: var(--response);
  }

  .error .arrow {
    --color: var(--error);
  }

  .arrow::after {
    content: "";
    position: absolute;
    bottom: -6px;
    border: 5px solid transparent;
  }

  .ui .arrow::after {
    right: -2px;
    border-left: 8px solid var(--color);
    border-right: none;
  }

  .core .arrow::after {
    left: -2px;
    border-right: 8px solid var(--color);
    border-left: none;
  }

  .name {
    display: block;
    font-family: ui-monospace, "SF Mono", Menlo, monospace;
    color: var(--color);
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }

  .message .name {
    color: var(--fg);
  }

  .ui .name {
    text-align: left;
  }

  .core .name {
    text-align: right;
  }

  .gist {
    color: var(--muted);
  }

  li {
    animation: appear 0.25s ease-out;
  }

  @keyframes appear {
    from {
      opacity: 0;
      transform: translateY(-4px);
    }
  }

  .controls {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 0.4rem;
    margin-bottom: 0.6rem;
  }

  .count,
  .every,
  .direction,
  .wire,
  dt {
    color: var(--muted);
    font-size: 0.85rem;
  }

  .every {
    display: block;
    margin-top: 0.5rem;
  }

  .detail {
    position: sticky;
    top: 0.5rem;
    border: 1px solid var(--line);
    background: var(--panel);
    border-radius: 8px;
    padding: 0.9rem 1rem;
  }

  .inline .detail {
    position: static;
  }

  .detail h3 {
    margin: 0.1rem 0 0.4rem;
    font-size: 1.1rem;
  }

  .detail p {
    margin: 0 0 0.6rem;
  }

  .direction {
    margin: 0;
  }

  dl {
    margin: 0 0 0.6rem;
  }

  dd {
    margin: 0 0 0.5rem;
  }

  .doc {
    font-size: 0.9rem;
  }

  pre {
    max-height: 18rem;
    overflow: auto;
    font-size: 0.8rem;
    background: var(--node);
    border-radius: 6px;
    padding: 0.6rem;
    margin: 0;
  }

  @media (max-width: 800px) {
    .body {
      grid-template-columns: minmax(0, 1fr);
    }

    .detail {
      position: static;
    }

    ol {
      max-height: 22rem;
    }
  }
</style>
