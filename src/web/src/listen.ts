import { on } from "svelte/events";

type Handler<K extends keyof HTMLElementEventMap> = (
  event: HTMLElementEventMap[K] & { currentTarget: HTMLElement },
) => void;

/**
 * Adds a listener to the element itself. Use it for touch and pointer events, because Svelte adds their event
 * attributes to the document, which slows down scrolling in WebKit.
 */
export function listen<K extends keyof HTMLElementEventMap>(type: K, handler: Handler<K>) {
  return (node: HTMLElement) => on(node, type, handler as (event: Event) => void);
}
