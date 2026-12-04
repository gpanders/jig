import { createContext } from "svelte";
import type { Pane } from "./pane.svelte.ts";

/** The pane that a component shows. */
export const [usePane, providePane] = createContext<Pane>();
