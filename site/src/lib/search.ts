/** The part of a page from one heading to the next, as plain text. */
export type SearchSection = { group: string; page: string; heading: string; href: string; text: string };

/** A search result: a section and an excerpt of its text. */
export type Hit = { section: SearchSection; excerpt: string };

const headingTag = /<h([1-4]) id="([^"]*)">([\s\S]*?)<\/h\1>/g;
const blockTag =
  /<\/?(?:p|div|li|ul|ol|pre|blockquote|table|thead|tbody|tr|th|td|hr|br|h[1-6]|dt|dd|dl|section|article|header|footer|nav|figure|figcaption)\b[^>]*>/gi;
const entities: Record<string, string> = { amp: "&", lt: "<", gt: ">", quot: '"', apos: "'" };

function decodeEntity(match: string, name: string, hex: string, dec: string): string {
  if (name) return entities[name] ?? match;
  const code = hex ? Number.parseInt(hex, 16) : Number.parseInt(dec, 10);
  if (!Number.isFinite(code) || code < 0 || code > 0x10ffff) return match;
  return String.fromCodePoint(code);
}

function plain(html: string): string {
  return html
    .replace(blockTag, " ")
    .replace(/<[^>]*>/g, "")
    .replace(/&(?:(amp|lt|gt|quot|apos)|#x([0-9a-fA-F]+)|#(\d+));/g, decodeEntity)
    .replace(/\s+/g, " ")
    .trim();
}

/**
 * Splits a rendered page at its headings. The first heading links to `href` and the others to their anchors. `group`
 * names the part of the site that holds the page.
 */
export function sectionsOf(page: { title: string; html: string }, href: string, group: string): SearchSection[] {
  const matches = [...page.html.matchAll(headingTag)];
  return matches.map((match, i) => {
    const end = i + 1 < matches.length ? matches[i + 1].index : page.html.length;
    return {
      group,
      page: page.title,
      heading: plain(match[3]),
      href: i === 0 ? href : `${href}#${match[2]}`,
      text: plain(page.html.slice(match.index + match[0].length, end)),
    };
  });
}

/**
 * The sections that hold every word of `query`, ignoring case. Sections whose heading holds a word come first. Both
 * groups keep the order of `sections`.
 */
export function search(sections: SearchSection[], query: string): Hit[] {
  const words = query.toLowerCase().split(/\s+/).filter(Boolean);
  if (words.length === 0) return [];
  const headingHits: Hit[] = [];
  const textHits: Hit[] = [];
  for (const section of sections) {
    const page = section.page.toLowerCase();
    const heading = section.heading.toLowerCase();
    const text = section.text.toLowerCase();
    if (!words.every((word) => page.includes(word) || heading.includes(word) || text.includes(word))) continue;
    if (!words.some((word) => heading.includes(word) || text.includes(word))) continue;
    const hit = { section, excerpt: excerpt(section.text, text, words) };
    if (words.some((word) => heading.includes(word))) headingHits.push(hit);
    else textHits.push(hit);
  }
  return [...headingHits, ...textHits];
}

function excerpt(text: string, lower: string, words: string[]): string {
  const found = words.map((word) => lower.indexOf(word)).filter((i) => i >= 0);
  const start = Math.max(0, (found.length > 0 ? Math.min(...found) : 0) - 60);
  const end = start + 160;
  return `${start > 0 ? "…" : ""}${text.slice(start, end)}${end < text.length ? "…" : ""}`;
}
