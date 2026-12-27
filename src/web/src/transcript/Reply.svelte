<script lang="ts">
  import Markdown from "./Markdown.svelte";
  import type { Text } from "./model.svelte.ts";
  import { shows } from "./shown.ts";
  import Stamp from "./Stamp.svelte";

  let { item }: { item: Text } = $props();
</script>

{#if item.text.trim().length > 0}
  <div class="reply" use:shows={item}>
    <Stamp time={item.time} />
    <Markdown text={item.text} complete={item.complete} rendered={item.fadeIn} />
  </div>
{/if}

<style>
  .reply {
    font-family: var(--reply-font);
    font-size: var(--reply-size);
    line-height: 1.65;
    overflow-wrap: anywhere;
  }
</style>
