<script lang="ts">
  import { onMount } from "svelte";
  import { app } from "../state.svelte.ts";
  import * as transcript from "./transcript.ts";

  let view: HTMLElement;
  let jump: HTMLButtonElement;
  let attached = $state(false);

  onMount(() => {
    transcript.attach(view, jump);
    attached = true;
  });

  $effect(() => {
    if (attached) transcript.setThinking(app.options.thinking);
  });

  $effect(() => {
    if (attached) transcript.setTools(app.options.tools);
  });

  $effect(() => {
    if (attached) transcript.setTimestamps(app.options.timestamps);
  });
</script>

<div id="transcript-wrap">
  <main id="transcript" bind:this={view}></main>
  <button id="jump-bottom" hidden bind:this={jump} onclick={() => transcript.jumpToBottom()}>↓ Jump to bottom</button>
</div>
