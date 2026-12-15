import { error } from "@sveltejs/kit";
import markdown from "$markdown";

/** Returns the Markdown of the page at `address`, or a 404 error when there is none. */
export function markdownPage(address: string): Response {
  const text = markdown[address];
  if (text === undefined) error(404, "No such page");
  return new Response(text, { headers: { "Content-Type": "text/markdown; charset=utf-8" } });
}

/** Returns the addresses of the pages under `parent` that have Markdown. */
export function markdownChildren(parent: string): string[] {
  return Object.keys(markdown)
    .filter((address) => address.startsWith(`${parent}/`) && !address.slice(parent.length + 1).includes("/"))
    .map((address) => address.slice(parent.length + 1));
}
