import { markdownPage } from "#lib/markdown.ts";

export const prerender = true;

export const GET = () => markdownPage("/docs");
