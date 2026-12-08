<script lang="ts">
  import { onMount } from "svelte";
  import machine from "$machine";
  import wasm from "$agentWasm?url";
  import StateMachine from "#lib/StateMachine.svelte";

  let module = $state<WebAssembly.Module | null>(null);
  let failed = $state(false);

  onMount(() => {
    WebAssembly.compileStreaming(fetch(wasm)).then(
      (compiled) => (module = compiled),
      () => (failed = true),
    );
  });
</script>

<svelte:head>
  <title>State machine · jig</title>
</svelte:head>

<article class="prose">
  <h1>Agent state machine</h1>
  <p>
    This page runs the agent's real state machine, <code>Agent.handle</code>, compiled to WebAssembly. Each button
    sends one event to it and shows the commands that it returns. The chart holds the {machine.graph.nodes.length} states
    and {machine.graph.edges.filter((e) => e.from !== e.to).length} transitions found by trying every sample event in
    every state reached from a new agent.
  </p>
</article>

{#if module}
  <StateMachine graph={machine.graph} layout={machine.layout} {module} />
{:else if failed}
  <p>The WebAssembly module did not load.</p>
{:else}
  <p>Loading the state machine…</p>
{/if}
