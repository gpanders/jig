<script lang="ts">
  import { onDestroy, onMount } from "svelte";
  import wasm from "$journalWasm?url";
  import Icon from "./Icon.svelte";
  import { Disk, holds, operations, sectorSize, type Fate, type Op, type Outcome } from "./journal.ts";

  const all = 1_000_000;
  const prompts = ["one", "two", "three", "four"];

  let disk = $state<Disk | null>(null);
  let failed = $state(false);
  let seed = $state(1);
  let step = $state(0);
  let outcome = $state<Outcome | null>(null);
  let checks = $state<boolean[] | null>(null);
  let playing = $state(false);
  let timer: ReturnType<typeof setInterval> | undefined;

  onMount(() => {
    WebAssembly.compileStreaming(fetch(wasm)).then(
      (module) => (disk = new Disk(module)),
      () => (failed = true),
    );
  });

  onDestroy(pause);

  const isJournal = (op: Op) => op.path?.endsWith(".jsonl");
  const plan = $derived(disk ? operations(disk.crash(seed, all).trace) : []);
  const final = $derived(disk?.crash(seed, all).file ?? "");
  const view = $derived(disk ? disk.crash(seed, step, 0) : null);
  const fates = $derived(outcome ? operations(outcome.trace) : []);
  const current = $derived(step > 0 ? plan[step - 1] : null);
  const sectors = $derived(Math.ceil(Math.max(final.length, outcome?.file?.length ?? 0) / sectorSize));

  function covers(op: Op, sector: number) {
    if (op.kind !== "write" || !isJournal(op) || !op.len) return false;
    return op.offset! < (sector + 1) * sectorSize && op.offset! + op.len > sector * sectorSize;
  }

  type SectorState = "empty" | "pending" | "durable" | Fate;

  function sectorState(sector: number): SectorState {
    const done = plan.slice(0, step);
    const written = done.findLastIndex((op) => covers(op, sector));
    if (written < 0) return "empty";
    const synced = done.findLastIndex((op) => op.kind === "sync" && isJournal(op));
    if (written < synced) return "durable";
    if (!outcome) return "pending";
    const fate = fates.findLast((op) => op.index > synced + 1 && covers(op, sector) && op.fate)?.fate;
    return fate ?? "landed";
  }

  function text(sector: number) {
    const file = (outcome ? outcome.file : view?.file) ?? "";
    return file
      .slice(sector * sectorSize, (sector + 1) * sectorSize)
      .replaceAll("\n", "⏎")
      .replaceAll("\0", "·")
      .padEnd(sectorSize, " ");
  }

  function describe(op: Op) {
    const name = isJournal(op) ? "the journal" : `the ${op.path} directory`;
    switch (op.kind) {
      case "write":
        if (!op.len) return "Create the empty journal file.";
        return `Write sector ${op.offset! / sectorSize} of the journal, bytes ${op.offset} to ${op.offset! + op.len - 1}. It is not durable until the next sync.`;
      case "read":
        return `Read sector ${op.offset! / sectorSize}, to change only part of it.`;
      case "sync":
        return "Sync the journal file. Its pending writes are now durable, and the record is acknowledged.";
      case "sync_dir":
        return `Sync ${name}, so that the new file's name is durable.`;
      default:
        return `Look up ${name}.`;
    }
  }

  function pause() {
    clearInterval(timer);
    playing = false;
  }

  function advance() {
    if (outcome || step >= plan.length) return pause();
    step++;
  }

  function play() {
    if (playing) return pause();
    if (outcome || step >= plan.length) restart();
    playing = true;
    timer = setInterval(advance, 350);
  }

  function restart() {
    pause();
    outcome = null;
    step = 0;
  }

  function pull() {
    pause();
    if (disk) outcome = disk.crash(seed, step);
  }

  function reseed(next: number) {
    restart();
    checks = null;
    seed = Math.max(0, Math.floor(next));
  }

  function checkAll() {
    if (!disk) return;
    checks = Array.from({ length: plan.length + 1 }, (_, n) => holds(disk!.crash(seed, n)));
  }

  const count = (n: number, noun: string) => `${n} ${noun}${n === 1 ? "" : "s"}`;

  const counts = $derived.by(() => {
    const c: Record<Fate, number> = { lost: 0, torn: 0, reordered: 0, landed: 0 };
    for (const op of fates) if (op.fate) c[op.fate]++;
    return c;
  });
  const pending = $derived(counts.lost + counts.torn + counts.reordered + counts.landed);
</script>

<figure class="crash">
  {#if failed}
    <p>The WebAssembly module did not load.</p>
  {:else if !disk || !view}
    <p>Loading the journal…</p>
  {:else}
    <div class="controls">
      <button
        class="icon"
        onclick={play}
        title={playing ? "Pause" : outcome || step >= plan.length ? "Write again" : "Write"}
        aria-label={playing ? "Pause" : outcome || step >= plan.length ? "Write again" : "Write"}
      >
        <Icon name={playing ? "pause" : "play"} />
      </button>
      <button
        class="icon"
        onclick={advance}
        disabled={playing || !!outcome || step >= plan.length}
        title="Step forward"
        aria-label="Step forward"
      >
        <Icon name="forward" />
      </button>
      <button class="plug" onclick={pull} disabled={!!outcome}>Pull the plug</button>
      <button onclick={restart} disabled={step === 0 && !outcome}>Reset</button>
      <label>
        Seed
        <input type="number" min="0" value={seed} onchange={(e) => reseed(Number(e.currentTarget.value))} />
      </label>
      <button onclick={() => reseed(seed + 1)}>Next seed</button>
    </div>

    <ol class="ops" aria-label="Disk operations">
      {#each plan as op, i (i)}
        <li
          class="{op.kind} {isJournal(op) ? '' : 'other'}"
          class:done={i < step}
          class:now={i === step - 1}
          title="{op.index}. {describe(op)}"
        >
          {#if checks}<span class="check" class:bad={!checks[i + 1]}>{checks[i + 1] ? "✓" : "✗"}</span>{/if}
        </li>
      {/each}
    </ol>
    <p class="what">
      {#if outcome}
        <strong>The power went out after operation {step}.</strong>
        {#if outcome.created}
          {#if pending}
            Of {count(pending, "pending write")}, the crash lost {counts.lost}, tore {counts.torn}, reordered
            {counts.reordered} and let {counts.landed} land.
          {:else}
            No write was pending.
          {/if}
          Then the disk restarted, and jig opened the journal again.
        {:else}
          The journal file did not exist yet.
        {/if}
      {:else if current}
        <span class="index">{step} of {plan.length}.</span> {describe(current)}
      {:else}
        jig is about to create a session and write four prompts to its journal on a simulated disk.
      {/if}
    </p>

    <div class="prompts">
      {#each prompts as prompt, i (prompt)}
        {@const acknowledged = i < (outcome ?? view).written.length}
        {@const kept = outcome ? i < outcome.kept.length : null}
        <span class="prompt" class:acknowledged class:kept class:missing={outcome && acknowledged && !kept}>
          {prompt}
          {#if outcome && kept}kept{:else if outcome && acknowledged}lost{:else if acknowledged}acknowledged{/if}
        </span>
      {/each}
    </div>

    <div class="sectors" aria-label="The journal file, by sector">
      {#each { length: sectors } as _, i (i)}
        <span class="sector {sectorState(i)}" title="sector {i}: {sectorState(i)}"><code>{text(i)}</code></span>
      {/each}
    </div>
    <p class="legend">
      <span class="sector pending">pending</span> written, not synced
      <span class="sector durable">durable</span> synced
      {#if outcome}
        <span class="sector lost">lost</span>
        <span class="sector torn">torn</span>
        <span class="sector reordered">reordered</span>
        <span class="sector landed">landed</span>
      {/if}
    </p>

    {#if outcome}
      <p class="verdict" class:bad={!holds(outcome)}>
        {#if !outcome.created}
          ✓ There was no session yet, so there was nothing to lose.
        {:else if holds(outcome)}
          ✓ jig acknowledged {count(outcome.written.length, "prompt")} before the crash and kept {outcome.kept.length}. Every
          acknowledged prompt survived.
          {#if outcome.kept.length > outcome.written.length}The writes of a prompt that was not acknowledged yet also landed.{/if}
        {:else}
          ✗ An acknowledged prompt was lost ({outcome.open_error ?? "missing records"}). Seed {seed} with a crash after {step}
          operations reproduces it.
        {/if}
      </p>
    {/if}

    <p class="sweep">
      <button onclick={checkAll}>Check every crash point</button>
      {#if checks}
        {checks.filter(Boolean).length} of {checks.length} crash points for seed {seed} keep every acknowledged prompt.
      {/if}
    </p>
  {/if}
</figure>

<style>
  .crash {
    margin: 0;
    border: 1px solid var(--line);
    background: var(--panel);
    border-radius: 8px;
    padding: 1rem;
  }

  .controls,
  .prompts,
  .legend {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 0.4rem;
  }

  .plug:not(:disabled) {
    border-color: var(--warn);
    color: var(--warn);
    font-weight: 600;
  }

  label {
    color: var(--muted);
    font-size: 0.9rem;
  }

  input {
    width: 4.5rem;
    font: inherit;
  }

  .ops {
    list-style: none;
    display: flex;
    gap: 2px;
    margin: 1rem 0 0.2rem;
    padding: 0 0 1rem;
  }

  .ops li {
    flex: 1;
    height: 1.1rem;
    border-radius: 2px;
    background: var(--line);
    opacity: 0.45;
    position: relative;
  }

  .ops li.write {
    background: var(--warn);
  }

  .ops li.sync,
  .ops li.sync_dir {
    background: var(--in);
  }

  .ops li.read,
  .ops li.other {
    background: var(--muted);
  }

  .ops li.done {
    opacity: 1;
  }

  .ops li.now {
    outline: 2px solid var(--fg);
  }

  .check {
    position: absolute;
    top: 1.15rem;
    left: 50%;
    transform: translateX(-50%);
    font-size: 0.65rem;
    color: var(--in);
  }

  .check.bad {
    color: var(--warn);
  }

  .what {
    min-height: 3em;
  }

  .index,
  .legend {
    color: var(--muted);
    font-size: 0.85rem;
  }

  .prompt {
    border: 1px solid var(--line);
    border-radius: 999px;
    padding: 0.1rem 0.7rem;
    font-size: 0.9rem;
    color: var(--muted);
  }

  .prompt.acknowledged {
    color: var(--fg);
    border-color: var(--in);
  }

  .prompt.missing {
    border-color: var(--warn);
    color: var(--warn);
  }

  .sectors {
    display: grid;
    grid-template-columns: repeat(auto-fill, minmax(10.5rem, 1fr));
    gap: 3px;
    margin: 0.8rem 0 0.4rem;
  }

  .sector {
    border-radius: 3px;
    padding: 0.1rem 0.3rem;
    background: var(--node);
    border: 1px solid var(--line);
    font-size: 0.8rem;
  }

  .sectors code {
    background: none;
    padding: 0;
    white-space: pre;
    font-size: 0.78rem;
  }

  .sector.empty {
    opacity: 0.4;
  }

  .sector.pending {
    border-color: var(--warn);
    background: color-mix(in srgb, var(--warn) 14%, transparent);
  }

  .sector.durable,
  .sector.landed {
    border-color: var(--in);
    background: color-mix(in srgb, var(--in) 14%, transparent);
  }

  .sector.lost {
    border-color: #c0392b;
    background: color-mix(in srgb, #c0392b 16%, transparent);
  }

  .sector.torn {
    border-color: #c0392b;
    border-style: dashed;
  }

  .sector.reordered {
    border-color: var(--accent);
    background: color-mix(in srgb, var(--accent) 12%, transparent);
  }

  .legend .sector {
    margin-left: 0.6rem;
  }

  .verdict {
    font-weight: 600;
    color: var(--in);
  }

  .verdict.bad {
    color: var(--warn);
  }

  .sweep {
    margin-bottom: 0;
    color: var(--muted);
  }
</style>
