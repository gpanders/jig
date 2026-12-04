import type { Pane } from "./pane.svelte.ts";

/** The panes on the page, and the one with focus. */
export const layout = $state({
  panes: [] as Pane[],
  focused: null as Pane | null,
});
