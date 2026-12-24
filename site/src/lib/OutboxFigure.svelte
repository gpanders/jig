<script lang="ts">
  import { onDestroy, onMount } from "svelte";
  import wasm from "$outboxWasm?url";
  import Icon from "./Icon.svelte";
  import { Outbox, type Kind, type View } from "./outbox.ts";

  const limit = 128;
  const buttons: { kind: Kind; name: string }[] = [
    { kind: "text", name: "Text delta" },
    { kind: "thinking", name: "Thinking delta" },
    { kind: "tool_one", name: "Output of call 1" },
    { kind: "tool_two", name: "Output of call 2" },
    { kind: "activity", name: "Agent update" },
    { kind: "response", name: "Response" },
  ];
  const speeds = [
    { name: "every 0.5 s", ms: 500 },
    { name: "every 5 s", ms: 5000 },
    { name: "never", ms: 0 },
  ];

  let outbox: Outbox | null = null;
  let failed = $state(false);
  let view = $state<View | null>(null);
  let what = $state("The core puts messages on the left. The client reads them on the right.");
  let received = $state<{ tag: string; text: string }[]>([]);
  let streaming = $state(false);
  let speed = $state(1);
  let stream: ReturnType<typeof setInterval> | undefined;
  let reader: ReturnType<typeof setInterval> | undefined;

  onMount(() => {
    WebAssembly.compileStreaming(fetch(wasm)).then(
      (module) => {
        outbox = new Outbox(module, limit);
        view = outbox.reset(limit);
      },
      () => (failed = true),
    );
  });

  onDestroy(stop);

  const delta = (kind: Kind) => kind !== "activity" && kind !== "response";

  function put(kind: Kind, times = 1) {
    if (!outbox || !view || view.gave_up) return;
    const before = view;
    view = outbox.put(kind, times);
    if (view.gave_up) {
      stop();
      what = `The queue passed ${view.hard} bytes, 32 times the limit. The outbox freed every message, and the core closes the connection.`;
    } else if (view.stale && !before.stale) {
      what = `The queue passed its limit of ${limit} bytes. The outbox dropped every message that the client can recover and marked the client stale. A response cannot be recovered, so it stays.`;
    } else if (before.stale && delta(kind)) {
      if (!streaming) what = "The client is stale, so the outbox drops the message at once. The client recovers it later.";
    } else if (streaming) {
      return;
    } else if (view.queue.length === before.queue.length && delta(kind)) {
      what = "The delta merged into the delta before it, so the queue holds one message for both.";
    } else {
      what = "The core queued the message without waiting for the client.";
    }
  }

  function read() {
    if (!outbox || !view || view.gave_up) return;
    view = outbox.read();
    received = [...received, ...view.sent].slice(-8);
    if (view.news.includes("stale")) {
      view = outbox.put("messages_dropped");
      what =
        "The client caught up after it missed messages. The writer reported it stale, so the Loop queued messages_dropped, followed by the current state. The client then requests a replay.";
    } else if (view.sent.length > 0) {
      what = `The writer sent ${view.sent.length === 1 ? "1 message" : `${view.sent.length} messages`} to the client.`;
    } else {
      what = "The queue was empty.";
    }
  }

  function toggleStream() {
    if (streaming) return stop();
    streaming = true;
    what = "The core puts a text delta every 150 ms. Deltas merge while they wait for the client.";
    stream = setInterval(() => put("text"), 150);
    schedule();
  }

  function schedule() {
    clearInterval(reader);
    const ms = speeds[speed].ms;
    if (streaming && ms > 0) reader = setInterval(read, ms);
  }

  function stop() {
    clearInterval(stream);
    clearInterval(reader);
    streaming = false;
  }

  function reset() {
    stop();
    if (!outbox) return;
    view = outbox.reset(limit);
    received = [];
    what = "The core puts messages on the left. The client reads them on the right.";
  }

  const percent = (n: number, of: number) => `${Math.min(100, (n / of) * 100)}%`;
  const shown = (text: string) => text.replaceAll("\n", "⏎");
</script>

<figure class="outbox">
  {#if failed}
    <p>The WebAssembly module did not load.</p>
  {:else if !view}
    <p>Loading the outbox…</p>
  {:else}
    <div class="controls">
      <button
        class="icon"
        onclick={toggleStream}
        disabled={view.gave_up}
        title={streaming ? "Pause the reply" : "Stream a reply"}
        aria-label={streaming ? "Pause the reply" : "Stream a reply"}
      >
        <Icon name={streaming ? "pause" : "play"} />
      </button>
      <label>
        The client reads
        <select bind:value={speed} onchange={schedule}>
          {#each speeds as option, i (i)}<option value={i}>{option.name}</option>{/each}
        </select>
      </label>
      <button onclick={reset}>Reset</button>
    </div>
    <div class="stage">
      <section>
        <h4>Core</h4>
        <p class="role"><code>put</code> never waits.</p>
        <div class="buttons">
          {#each buttons as button (button.kind)}
            <button onclick={() => put(button.kind)} disabled={view.gave_up}>{button.name}</button>
          {/each}
          <button onclick={() => put("response", 200)} disabled={view.gave_up}>200 responses</button>
        </div>
      </section>

      <section class="queue">
        <h4>Outbox</h4>
        <div class="meter" title="Bytes that count toward the limit">
          <span class="fill" class:over={view.stale} style:width={percent(view.bytes, limit)}></span>
          <span class="label">{view.bytes} of {limit} bytes</span>
        </div>
        <div class="meter hard" title="All queued bytes, against 32 times the limit">
          <span class="fill" style:width={percent(view.queued, view.hard)}></span>
          <span class="label">{view.queued} of {view.hard} bytes before the outbox gives up</span>
        </div>
        <p class="flags">
          {#if view.gave_up}<span class="flag bad">gave up</span>
          {:else if view.stale}<span class="flag warn">client stale</span>
          {:else}<span class="flag ok">client current</span>{/if}
        </p>
        <ol class="entries">
          {#each view.queue as entry, i (i)}
            <li class:exempt={entry.exempt}>
              <code>{entry.tag}</code>
              {#if entry.text}<span class="text">{shown(entry.text)}</span>{/if}
              <span class="size">{entry.exempt ? "exempt" : `${entry.bytes} B`}</span>
            </li>
          {:else}
            <li class="empty">empty</li>
          {/each}
        </ol>
      </section>

      <section>
        <h4>Client</h4>
        <p class="role">A writer task sends the queue to it.</p>
        <button onclick={read} disabled={view.gave_up}>Read</button>
        <ol class="entries received">
          {#each received as entry, i (i)}
            <li><code>{entry.tag}</code> <span class="text">{shown(entry.text)}</span></li>
          {/each}
        </ol>
      </section>
    </div>

    <p class="what">{what}</p>
  {/if}
</figure>

<style>
  .outbox {
    margin: 0;
    border: 1px solid var(--line);
    background: var(--panel);
    border-radius: 8px;
    padding: 1rem;
  }

  .stage {
    display: grid;
    grid-template-columns: minmax(0, 0.8fr) minmax(0, 1.4fr) minmax(0, 0.9fr);
    gap: 0.6rem;
  }

  section {
    border: 1px solid var(--line);
    border-radius: 8px;
    padding: 0.7rem 0.8rem;
    background: var(--node);
    min-width: 0;
  }

  .queue {
    border-color: var(--accent);
  }

  h4 {
    margin: 0;
    font-size: 1rem;
  }

  .role,
  .what,
  .size,
  .empty,
  label {
    color: var(--muted);
    font-size: 0.85rem;
  }

  .role {
    margin: 0.2rem 0 0.6rem;
  }

  .buttons {
    display: flex;
    flex-direction: column;
    gap: 0.3rem;
  }

  select {
    font: inherit;
    font-size: 0.85rem;
    color: var(--fg);
    background: var(--panel);
    border: 1px solid var(--line);
    border-radius: 6px;
    padding: 0.25rem 0.7rem;
    cursor: pointer;
  }

  button {
    font-size: 0.85rem;
    padding: 0.25rem 0.7rem;
    text-align: left;
  }

  .meter {
    position: relative;
    height: 1.3rem;
    margin-top: 0.5rem;
    border: 1px solid var(--line);
    border-radius: 4px;
    overflow: hidden;
  }

  .fill {
    position: absolute;
    inset: 0 auto 0 0;
    background: color-mix(in srgb, var(--in) 35%, transparent);
    transition: width 0.2s;
  }

  .fill.over,
  .hard .fill {
    background: color-mix(in srgb, var(--warn) 35%, transparent);
  }

  .label {
    position: relative;
    padding-left: 0.4rem;
    font-size: 0.75rem;
  }

  .hard .label {
    color: var(--muted);
  }

  .flags {
    margin: 0.5rem 0;
  }

  .flag {
    font-size: 0.75rem;
    border-radius: 999px;
    padding: 0.05rem 0.6rem;
    border: 1px solid;
  }

  .ok {
    color: var(--in);
  }

  .warn,
  .bad {
    color: var(--warn);
    font-weight: 600;
  }

  .entries {
    list-style: none;
    padding: 0;
    margin: 0;
    display: flex;
    flex-direction: column;
    gap: 0.2rem;
    font-size: 0.8rem;
    max-height: 14rem;
    overflow-y: auto;
  }

  .entries li {
    display: flex;
    gap: 0.4rem;
    align-items: baseline;
    border: 1px solid var(--line);
    border-radius: 4px;
    padding: 0.1rem 0.4rem;
    background: var(--panel);
  }

  .entries li.exempt {
    border-style: dashed;
  }

  .entries li.empty {
    border: none;
    background: none;
  }

  .text {
    flex: 1;
    min-width: 0;
    overflow-wrap: anywhere;
    font-family: ui-monospace, "SF Mono", Menlo, monospace;
    font-size: 0.75rem;
  }

  .received {
    margin-top: 0.6rem;
  }

  .controls {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 0.5rem;
    margin-bottom: 0.8rem;
  }

  .what {
    min-height: 2.6em;
    margin-bottom: 0;
  }

  @media (max-width: 640px) {
    .stage {
      grid-template-columns: minmax(0, 1fr);
    }

    .buttons {
      flex-direction: row;
      flex-wrap: wrap;
    }
  }
</style>
