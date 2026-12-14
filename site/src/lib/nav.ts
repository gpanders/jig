import { resolve } from "$app/paths";
import docs from "$docs-nav";
import pages from "$pages-nav";
import type { Group } from "./SidebarPage.svelte";

/** The sidebar of the user docs, with `current` the slug of the page shown, or "" for the docs index. */
export function docsGroups(current: string): Group[] {
  return [
    {
      items: [
        { href: resolve("/docs"), title: "Overview", current: current === "", headings: docs.intro.headings },
        ...docs.pages.map((page) => ({
          href: resolve("/docs/[slug]", { slug: page.slug }),
          title: page.title,
          current: page.slug === current,
          headings: page.headings,
        })),
      ],
    },
  ];
}

/**
 * The sidebar of the architecture guide, with `current` the slug of the section shown, "" for the guide's index, or
 * `map`, `machine` or `protocol` for an explorer.
 */
export function guideGroups(current: string): Group[] {
  return [
    {
      items: [
        { href: resolve("/docs/architecture"), title: "Introduction", current: current === "" },
        ...pages.sections.map((section) => ({
          href: resolve("/docs/architecture/[slug]", { slug: section.slug }),
          title: section.title,
          current: section.slug === current,
          headings: section.headings,
        })),
      ],
    },
    {
      label: "Explorers",
      items: [
        { href: resolve("/docs/map"), title: "Module map", current: current === "map" },
        { href: resolve("/docs/machine"), title: "State machine", current: current === "machine" },
        { href: resolve("/docs/protocol"), title: "Protocol", current: current === "protocol" },
      ],
    },
  ];
}
