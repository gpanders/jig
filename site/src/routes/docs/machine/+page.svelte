<script lang="ts">
  import SidebarPage from "#lib/SidebarPage.svelte";
  import { guideGroups } from "#lib/nav.ts";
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

<SidebarPage groups={guideGroups("machine")}>
  <article class="prose">
    <h1>Agent state machine</h1>
    <p>
      jig is a coding agent. You send it a prompt, it sends the conversation to a language model, and the model replies.
      The reply can ask for tool calls, such as running a shell command or editing a file. jig runs them, adds the
      results to the conversation and asks the model again, until the model replies without tool calls.
    </p>
    <p>Four terms describe this loop:</p>
    <ul>
      <li>A <strong>step</strong> is one request to the model, its reply and the tool calls in the reply.</li>
      <li>A <strong>turn</strong> is the steps from a prompt until the model is done.</li>
      <li>
        <strong>Hooks</strong> are extension code that runs at fixed points: before and after each turn, step and tool
        call. Hooks can block a call, change a request or continue a turn.
      </li>
      <li>
        An <strong>event</strong> is news for the agent that does not come from the user, such as a finished background
        job.
      </li>
    </ul>
    <p>
      This page runs jig's real state machine for one agent, <code>Agent.handle</code>, compiled to WebAssembly. The
      machine does no work itself. It receives an event, changes state and returns <em>commands</em>, such as "send the
      request". The Loop, the part of jig that does the work, runs the commands and sends their results back as new events. Point at a state to read
      what it means, and press an event button to step the machine. Press Play to watch a normal run, and inject faults into it to see how the machine responds. The chart holds the {machine.graph.nodes.length}
      states and {machine.graph.edges.filter((e) => e.from !== e.to).length} transitions found by trying every sample
      event in every state reached from a new agent.
    </p>
  </article>

  {#if module}
    <StateMachine graph={machine.graph} layout={machine.layout} {module} />
  {:else if failed}
    <p>The WebAssembly module did not load.</p>
  {:else}
    <p>Loading the state machine…</p>
  {/if}
</SidebarPage>

