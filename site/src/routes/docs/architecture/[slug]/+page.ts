import { error } from "@sveltejs/kit";
import pages from "$pages";
import type { EntryGenerator, PageLoad } from "./$types";

export const entries: EntryGenerator = () => pages.sections.map(({ slug }) => ({ slug }));

export const load: PageLoad = ({ params }) => {
  const index = pages.sections.findIndex((s) => s.slug === params.slug);
  if (index < 0) error(404, "No such section");
  return { index };
};
