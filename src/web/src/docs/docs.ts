/** A page of the docs, as the index table lists it. */
export type Page = { slug: string; title: string };

/** The part of a page from one heading to the next. */
export type Section = { page: string; pageTitle: string; id: string; heading: string; text: string };

/** A search result: a section and an excerpt of its text. */
export type Hit = { section: Section; excerpt: string };

const tableRow = /^\|\s*\[([^\]]+)\]\(([\w-]+)\.md\)/gm;
const headingLine = /^(#{1,4})\s+(.*)$/;

/** The pages that the table in `index.md` lists, in order. */
export function pagesOf(index: string): Page[] {
  return [...index.matchAll(tableRow)].map(([, title, slug]) => ({ slug, title }));
}

/** The text of a heading without Markdown code marks. */
export function plain(heading: string): string {
  return heading.replace(/`/g, "").trim();
}

/** The id of a heading, numbered when the page already has one with the same text. */
export function headingId(text: string, used: Map<string, number>): string {
  const base = plain(text)
    .toLowerCase()
    .replace(/[^\w\s-]/g, "")
    .trim()
    .replace(/\s+/g, "-");
  const count = used.get(base) ?? 0;
  used.set(base, count + 1);
  return count === 0 ? base : `${base}-${count}`;
}

/** Splits the page `slug` into sections at its headings. Lines in code blocks are text. */
export function sectionsOf(slug: string, markdown: string): Section[] {
  const sections: Section[] = [];
  const used = new Map<string, number>();
  let pageTitle = slug;
  let inCode = false;
  let lines: string[] = [];
  const close = () => {
    const last = sections.at(-1);
    if (last) last.text = lines.join("\n").trim();
    lines = [];
  };
  for (const line of markdown.split("\n")) {
    if (line.startsWith("```")) inCode = !inCode;
    const heading = inCode ? null : headingLine.exec(line);
    if (!heading) {
      lines.push(line);
      continue;
    }
    close();
    const text = plain(heading[2]);
    if (sections.length === 0) pageTitle = text;
    sections.push({ page: slug, pageTitle, id: headingId(heading[2], used), heading: text, text: "" });
  }
  close();
  return sections;
}

/**
 * The sections that hold every word of `query`, ignoring case. Sections whose heading holds a word come
 * first. Both groups keep the order of the docs.
 */
export function search(sections: Section[], query: string): Hit[] {
  const words = query.toLowerCase().split(/\s+/).filter(Boolean);
  if (words.length === 0) return [];
  const headingHits: Hit[] = [];
  const textHits: Hit[] = [];
  for (const section of sections) {
    const heading = section.heading.toLowerCase();
    const text = section.text.toLowerCase();
    if (!words.every((word) => heading.includes(word) || text.includes(word))) continue;
    const hit = { section, excerpt: excerpt(section.text, words) };
    if (words.some((word) => heading.includes(word))) headingHits.push(hit);
    else textHits.push(hit);
  }
  return [...headingHits, ...textHits];
}

function excerpt(text: string, words: string[]): string {
  const flat = text.replace(/\s+/g, " ");
  const lower = flat.toLowerCase();
  const found = words.map((word) => lower.indexOf(word)).filter((i) => i >= 0);
  const at = found.length > 0 ? Math.min(...found) : 0;
  const start = Math.max(0, at - 60);
  return `${start > 0 ? "…" : ""}${flat.slice(start, start + 160)}${start + 160 < flat.length ? "…" : ""}`;
}

/** The section whose heading is `query`, ignoring case and code marks. */
export function exactHeading(sections: Section[], query: string): Section | undefined {
  const wanted = plain(query).toLowerCase();
  return sections.find((section) => section.heading.toLowerCase() === wanted);
}

/** The address in the docs view for a link in a page. */
export function docLink(href: string): string {
  if (/^[a-z]+:/i.test(href) || href.startsWith("#")) return href;
  const page = /^([\w-]+)\.md(#[\w-]+)?$/.exec(href);
  if (page) return `?p=${page[1]}${page[2] ?? ""}`;
  const example = /^\.\.\/(examples\/.+)$/.exec(href);
  if (example) return `?f=${example[1]}`;
  return href;
}
