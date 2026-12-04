<script lang="ts">
  import { app } from "../state.svelte.ts";
  import { clock } from "./model.svelte.ts";

  let { time }: { time: number } = $props();
</script>

{#if app.options.timestamps && time > 0}<time>{clock(time, false)}</time>{/if}

<style>
  time {
    margin-left: auto;
    padding-left: 10px;
    float: right;
    color: var(--muted);
    font: var(--small) var(--sans);
    font-style: normal;
    font-weight: normal;
  }
</style>
