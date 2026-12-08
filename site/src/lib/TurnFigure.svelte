<script lang="ts">
  import { onDestroy, onMount } from "svelte";
  import { fly } from "svelte/transition";
  import wasm from "$agentWasm?url";
  import { group, Machine, node, normal, record, type Play } from "./machine.ts";
  import * as notes from "./notes.ts";
  import Icon from "./Icon.svelte";

  type Entry = { label: string; to: string; commands: string[]; bytes: Uint8Array };

  let machine = $state<Machine | null>(null);
  let failed = $state(false);
  let log = $state<Entry[]>([]);
  let playing = $state(false);
  let timer: ReturnType<typeof setInterval> | undefined;

  onMount(() => {
    WebAssembly.compileStreaming(fetch(wasm)).then(
      (module) => (machine = new Machine(module)),
      () => (failed = true),
    );
  });

  onDestroy(pause);

  const last = $derived(log.at(-1));
  const current = $derived(last?.to ?? "idle");
  const done = $derived(log.length > 0 && current === "idle");
  const play = $derived.by(() => {
    const p: Play = { prompted: false, replies: 0 };
    for (const entry of log) record(p, entry.label);
    return p;
  });

  function step() {
    if (!machine) return;
    const index = normal(machine, play);
    if (index === null) return pause();
    const bytes = machine.save();
    const result = machine.step(index)!;
    log.push({ label: machine.events[index], to: node(result.agent), commands: result.commands, bytes });
  }

  function back() {
    pause();
    const entry = log.pop();
    if (entry) machine?.load(entry.bytes);
  }

  function pause() {
    clearInterval(timer);
    playing = false;
  }

  function reset() {
    pause();
    machine?.reset();
    log = [];
  }

  function toggle() {
    if (playing) return pause();
    if (done) reset();
    playing = true;
    step();
    timer = setInterval(step, 1500);
  }

  const short = (n: string) => n.replace(/^running\./, "");
</script>

<figure class="turn">
  {#if failed}
    <p>The WebAssembly module did not load.</p>
  {:else if !machine}
    <p>Loading the state machine…</p>
  {:else}
    <div class="stage">
      <div class="box loop">
        <h4>The Loop</h4>
        <p class="role">Does the work: hooks, requests, tool calls.</p>
        {#if last?.commands.length}
          {#key log.length}
            <ul in:fly={{ x: 60, duration: 400, delay: 350 }}>
              {#each last.commands as command, i (i)}
                <li><code>{command}</code> <span>{notes.commands[group(command)]}</span></li>
              {/each}
            </ul>
          {/key}
        {:else if last}
          <p class="role">No commands. It waits for the next event.</p>
        {/if}
      </div>

      <div class="wires">
        <div class="wire right">
          <span class="caption">event</span>
          {#if last}
            {#key log.length}
              <code in:fly={{ x: -60, duration: 350 }}>{last.label}</code>
            {/key}
          {/if}
        </div>
        <div class="wire left">
          <span class="caption">commands</span>
          {#if last}
            {#key log.length}
              <code in:fly={{ x: 60, duration: 350, delay: 250 }}>{last.commands.length || "none"}</code>
            {/key}
          {/if}
        </div>
      </div>

      <div class="box agent">
        <h4><code>Agent.handle</code></h4>
        <p class="role">Pure: no I/O. It changes state and returns commands.</p>
        <p class="state"><code>{short(current)}</code></p>
        <p class="note">{notes.states[current]}</p>
      </div>
    </div>

    <div class="controls">
      <button class="icon" onclick={back} disabled={log.length === 0} title="Step back" aria-label="Step back">
        <Icon name="back" />
      </button>
      <button
        class="icon"
        onclick={toggle}
        title={playing ? "Pause" : done ? "Play again" : "Play"}
        aria-label={playing ? "Pause" : done ? "Play again" : "Play"}
      >
        <Icon name={playing ? "pause" : "play"} />
      </button>
      <button
        class="icon"
        onclick={step}
        disabled={playing || done}
        title="Step forward"
        aria-label="Step forward"
      >
        <Icon name="forward" />
      </button>
      <button onclick={reset} disabled={log.length === 0}>Reset</button>
      <span class="hint">
        {#if last}
          Step {log.length}: {notes.events[group(last.label)]}
        {:else}
          Play or step forward to send the first event: a prompt.
        {/if}
      </span>
    </div>

    <ol class="path">
      {#each log as entry, i (i)}
        <li class:now={i === log.length - 1}>{short(entry.to)}</li>
      {/each}
    </ol>
  {/if}
</figure>

<style>
  .turn {
    margin: 0;
    border: 1px solid var(--line);
    background: var(--panel);
    border-radius: 8px;
    padding: 1rem;
  }

  .stage {
    display: grid;
    grid-template-columns: minmax(0, 1fr) 11rem minmax(0, 1fr);
    gap: 0.6rem;
    align-items: stretch;
    min-height: 15rem;
  }

  .box {
    border: 1px solid var(--line);
    border-radius: 8px;
    padding: 0.7rem 0.8rem;
    background: var(--node);
    overflow: hidden;
  }

  .agent {
    border-color: var(--accent);
  }

  h4 {
    margin: 0;
    font-size: 1rem;
  }

  .role,
  .hint,
  .caption,
  .note,
  li span {
    color: var(--muted);
    font-size: 0.85rem;
  }

  .role {
    margin: 0.2rem 0 0.6rem;
  }

  .state code {
    font-size: 1.05rem;
    color: var(--accent);
    font-weight: 600;
  }

  .note {
    margin: 0.3rem 0 0;
  }

  ul {
    margin: 0;
    padding-left: 1rem;
    font-size: 0.85rem;
  }

  li {
    margin-bottom: 0.3rem;
  }

  .wires {
    display: flex;
    flex-direction: column;
    justify-content: space-around;
  }

  .wire {
    position: relative;
    border-bottom: 2px solid var(--accent);
    padding-bottom: 0.2rem;
    text-align: center;
    overflow: hidden;
  }

  .wire code {
    display: block;
    font-size: 0.72rem;
    overflow-wrap: anywhere;
  }

  .wire.left {
    border-color: var(--in);
  }

  .wire.right::after,
  .wire.left::after {
    content: "";
    position: absolute;
    bottom: -6px;
    border: 5px solid transparent;
  }

  .wire.right::after {
    right: 0;
    border-left: 8px solid var(--accent);
    border-right: none;
  }

  .wire.left::after {
    left: 0;
    border-right: 8px solid var(--in);
    border-left: none;
  }

  .controls {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 0.4rem;
    margin-top: 0.8rem;
  }

  button {
    font: inherit;
    color: var(--fg);
    background: var(--panel);
    border: 1px solid var(--line);
    border-radius: 6px;
    padding: 0.3rem 0.8rem;
    cursor: pointer;
  }

  button.icon {
    display: inline-flex;
    align-items: center;
    padding: 0.45rem 0.75rem;
  }

  button:disabled {
    color: var(--muted);
    cursor: default;
  }

  .path {
    list-style: none;
    display: flex;
    flex-wrap: wrap;
    gap: 0.25rem;
    padding: 0;
    margin: 0.7rem 0 0;
    font-family: ui-monospace, "SF Mono", Menlo, monospace;
    font-size: 0.72rem;
  }

  .path li {
    margin: 0;
    color: var(--muted);
  }

  .path li:not(:last-child)::after {
    content: " →";
  }

  .path li.now {
    color: var(--accent);
    font-weight: 600;
  }

  @media (max-width: 640px) {
    .stage {
      grid-template-columns: minmax(0, 1fr);
    }

    .wires {
      flex-direction: row;
      gap: 0.6rem;
    }

    .wire {
      flex: 1;
    }
  }
</style>
