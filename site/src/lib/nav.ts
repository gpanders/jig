import { resolve } from "$app/paths";
import docs from "$docs-nav";
import pages from "$pages-nav";
import type { Group } from "./SidebarPage.svelte";

/** The sidebar of the user docs, with `current` the slug of the page shown, or "" for the docs index. */
export function docsGroups(current: string): Group[] {
  return [
    {
      items: [
        { href: resolve("/"), title: "Overview", current: current === "", headings: docs.intro.headings },
        ...docs.pages.map((page) => ({
          href: resolve("/[slug]", { slug: page.slug }),
          title: page.title,
          current: page.slug === current,
          headings: page.headings,
        })),
      ],
    },
  ];
}

/** The sidebar of the architecture guide, with `current` the slug of the section shown, or "" for the guide's index. */
export function guideGroups(current: string): Group[] {
  return [
    {
      items: [
        { href: resolve("/architecture"), title: "Introduction", current: current === "" },
        ...pages.sections.map((section) => ({
          href: resolve("/architecture/[slug]", { slug: section.slug }),
          title: section.title,
          current: section.slug === current,
          headings: section.headings,
        })),
      ],
    },
    {
      label: "Explorers",
      items: [
        { href: resolve("/map"), title: "Module map" },
        { href: resolve("/machine"), title: "State machine" },
        { href: resolve("/protocol"), title: "Protocol" },
      ],
    },
  ];
}
