import { json } from "@sveltejs/kit";
import { resolve } from "$app/paths";
import docs from "$docs";
import pages from "$pages";
import { sectionsOf } from "#lib/search.ts";

export const prerender = true;

export const GET = () =>
  json([
    ...sectionsOf(docs.intro, resolve("/docs"), "Docs"),
    ...docs.pages.flatMap((page) => sectionsOf(page, resolve("/docs/[slug]", { slug: page.slug }), "Docs")),
    ...sectionsOf(pages.intro, resolve("/docs/architecture"), "Guide"),
    ...pages.sections.flatMap((section) =>
      sectionsOf(section, resolve("/docs/architecture/[slug]", { slug: section.slug }), "Guide"),
    ),
  ]);
