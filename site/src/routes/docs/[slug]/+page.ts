import { error } from "@sveltejs/kit";
import docs from "$docs";
import type { EntryGenerator, PageLoad } from "./$types";

export const entries: EntryGenerator = () => docs.pages.filter((page) => page.slug !== "protocol").map(({ slug }) => ({ slug }));

export const load: PageLoad = ({ params }) => {
  const index = docs.pages.findIndex((page) => page.slug === params.slug);
  if (index < 0) error(404, "No such page");
  return { index };
};
