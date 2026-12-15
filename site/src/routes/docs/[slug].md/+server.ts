import { markdownChildren, markdownPage } from "#lib/markdown.ts";
import type { EntryGenerator, RequestHandler } from "./$types";

export const prerender = true;

export const entries: EntryGenerator = () => markdownChildren("/docs").map((slug) => ({ slug }));

export const GET: RequestHandler = ({ params }) => markdownPage(`/docs/${params.slug}`);
