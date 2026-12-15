import { readdirSync, readFileSync } from "node:fs";
import { join, posix } from "node:path";
import { Marked, type Tokens } from "marked";
import type { Doc, Docs, Heading, Pages, Rendered } from "./src/lib/pages.ts";

/** Reads source files and builds the links that a page points to. */
export type Context = {
  /** Returns the text of a file under `src/`, or undefined when there is none. */
  read?: (path: string) => string | undefined;
  blob?: (path: string, line?: number) => string;
  /** Returns the address of the page for section `number`, or undefined when there is none. */
  section?: (number: number) => string | undefined;
  /** Returns the address for a link target. Throws when the target does not resolve. */
  link?: (href: string) => string;
  /** Returns the HTML of a code block in language `lang`. */
  highlight?: (code: string, lang: string) => string;
  /** Receives the Markdown of each loaded page at the page's address. */
  markdown?: (address: string, text: string) => void;
};

/** Builds the links of the user docs. */
export type DocsContext = {
  /** Returns the URL of a file in the repository, or undefined when there is none. */
  file: (path: string) => string | undefined;
  /** Returns the HTML of a code block in language `lang`. */
  highlight?: (code: string, lang: string) => string;
  /** Receives the Markdown of each loaded page at the page's address. */
  markdown?: (address: string, text: string) => void;
};

/** Code block languages supported by the site highlighter. */
export const highlightLanguages = ["lua", "sh", "json", "markdown"] as const;

/** Returns whether `lang` can be highlighted by the site build. */
export function isHighlightLanguage(lang: string): boolean {
  return lang === "text" || (highlightLanguages as readonly string[]).includes(lang);
}

const sourceRef = /^([\w/]+\.zig)(?::([\w.]+))?$/;
const sectionRef = /\bsection (\d+)\b/gi;
const figureComment = /^<!--\s*figure\s+[a-z-]+\s*-->\s*$/;

const escapeHtml = (text: string) =>
  text.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");

const slug = (text: string) =>
  text
    .toLowerCase()
    .replace(/[^\w\s-]/g, "")
    .trim()
    .replace(/\s+/g, "-");

/**
 * Returns the line that declares `name` as a function, constant or variable. A qualified name such as `Outer.inner`
 * names a declaration directly inside the container `Outer`. Throws unless there is exactly one.
 */
export function symbolLine(text: string, name: string): number {
  const lines = text.split("\n");
  const indent = (line: string) => line.length - line.trimStart().length;
  let from = 0;
  let to = lines.length;
  let depth: number | undefined;
  let found = 0;
  for (const part of name.split(".")) {
    const declaration = new RegExp(
      `^\\s*(?:pub\\s+)?(?:export\\s+)?(?:inline\\s+)?(?:fn\\s+${part}\\s*\\(|(?:const|var)\\s+${part}\\b)`,
    );
    const matches: number[] = [];
    for (let i = from; i < to; i++) {
      if (declaration.test(lines[i]) && (depth === undefined || indent(lines[i]) === depth)) matches.push(i);
    }
    if (matches.length === 0) throw new Error(`no declaration of ${name}`);
    if (matches.length > 1) {
      throw new Error(`${matches.length} declarations of ${name}, at lines ${matches.map((i) => i + 1).join(", ")}`);
    }
    found = matches[0];
    const outer = indent(lines[found]);
    const close = lines.findIndex((line, i) => i > found && indent(line) === outer && line.trimStart().startsWith("}"));
    from = found + 1;
    to = close < 0 ? lines.length : close;
    depth = outer + 4;
  }
  return found + 1;
}

/**
 * Renders a Markdown page to HTML. Also returns the Markdown with each link target replaced by its address. A code span or a link target that names a Zig file under `src/`, optionally with
 * `:symbol`, links to that file or line. "section 3" links to the page of section 3. Throws when a file, symbol or
 * section does not resolve.
 */
export function renderPage(markdown: string, context: Context): Rendered & { markdown: string } {
  let title = "";
  let inLink = false;
  const used = new Map<string, number>();
  const headings: Heading[] = [];
  const ids: string[] = [];
  const targets: { raw: string; href: string; target: string }[] = [];
  const sourceUrl = (text: string) => {
    if (!context.read || !context.blob) return undefined;
    const ref = sourceRef.exec(text);
    if (!ref) return undefined;
    const [, path, symbol] = ref;
    const source = context.read(path);
    if (source === undefined) throw new Error(`${text}: no file src/${path}`);
    if (!symbol) return context.blob(path);
    try {
      return context.blob(path, symbolLine(source, symbol));
    } catch (error) {
      throw new Error(`${text}: ${(error as Error).message} in src/${path}`);
    }
  };
  const marked = new Marked({
    gfm: true,
    renderer: {
      codespan({ text }: Tokens.Codespan) {
        const code = `<code>${escapeHtml(text)}</code>`;
        if (inLink) return code;
        const url = sourceUrl(text);
        return url === undefined ? code : `<a href="${escapeHtml(url)}">${code}</a>`;
      },
      link({ raw, href, tokens }: Tokens.Link) {
        const url = sourceUrl(href);
        const wasInLink = inLink;
        inLink = true;
        try {
          const body = this.parser.parseInline(tokens);
          const target = url ?? (context.link ? context.link(href) : href);
          targets.push({ raw, href, target });
          return `<a href="${escapeHtml(target)}">${body}</a>`;
        } finally {
          inLink = wasInLink;
        }
      },
      text(token: Tokens.Text | Tokens.Escape) {
        if ("tokens" in token && token.tokens) return this.parser.parseInline(token.tokens);
        const html = "escaped" in token && token.escaped ? token.text : escapeHtml(token.text);
        if (inLink || !context.section) return html;
        const section = context.section;
        return html.replace(sectionRef, (match, number: string) => {
          const href = section(Number(number));
          if (href === undefined) throw new Error(`${match}: no such section`);
          return `<a href="${escapeHtml(href)}">${match}</a>`;
        });
      },
      heading({ tokens, depth }: Tokens.Heading) {
        const plain = this.parser.parseInline(tokens, this.parser.textRenderer);
        if (depth === 1 && !title) title = plain;
        const base = slug(plain);
        const count = used.get(base) ?? 0;
        used.set(base, count + 1);
        const id = count === 0 ? base : `${base}-${count}`;
        ids.push(id);
        if (depth === 2) headings.push({ id, text: plain });
        return `<h${depth} id="${id}">${this.parser.parseInline(tokens)}</h${depth}>\n`;
      },
      html({ text }: Tokens.HTML | Tokens.Tag) {
        return figureComment.test(text.trim()) ? text : escapeHtml(text);
      },
      code({ text, lang }: Tokens.Code) {
        const language = lang?.trim().split(/\s+/)[0];
        if (language && context.highlight) return context.highlight(text, language);
        return `<pre><code>${escapeHtml(text)}\n</code></pre>\n`;
      },
    },
  });
  const html = marked.parse(markdown, { async: false });
  let resolved = "";
  let rest = markdown;
  for (const { raw, href, target } of targets) {
    const at = rest.indexOf(raw);
    if (at < 0) continue;
    resolved += rest.slice(0, at) + raw.replace(`](${href}`, `](${target}`);
    rest = rest.slice(at + raw.length);
  }
  return { title, html, headings, ids, markdown: resolved + rest };
}

const pageLink = /^(?:\.\/)?([\w-]+)\.md(?:#([\w-]+))?$/;
const indexEntry = /^\|\s*\[[^\]]*\]\(([\w-]+)\.md\)/gm;
const externalScheme = /^(?:https?|mailto):/i;
const anyScheme = /^[a-z][a-z0-9+.-]*:/i;

/**
 * Renders the user docs in `dir`: `index.md` and the pages that its table lists, in that order. A page's address is
 * `base/slug`. A link to another page becomes a page link, and a relative link outside `dir` becomes a link to the
 * repository file. Throws when a page is not listed or a link does not resolve, naming the file.
 */
export function loadDocs(dir: string, base: string, context: DocsContext): Docs {
  const indexText = readFileSync(join(dir, "index.md"), "utf8");
  const listed = [...indexText.matchAll(indexEntry)].map((m) => m[1]);
  const files = readdirSync(dir).filter((name) => name.endsWith(".md") && name !== "index.md");
  for (const name of files) {
    if (!listed.includes(name.slice(0, -3))) throw new Error(`${name}: not listed in index.md`);
  }
  for (const slug of listed) {
    if (!files.includes(`${slug}.md`)) throw new Error(`index.md: ${slug}.md: no such page`);
  }
  const address = (slug: string) => (slug === "index" ? `${base}/` : `${base}/${slug}`);
  const anchors: { from: string; href: string; slug: string; anchor: string }[] = [];
  const render = (slug: string): Doc => {
    const from = `${slug}.md`;
    const link = (href: string) => {
      if (externalScheme.test(href)) return href;
      if (anyScheme.test(href)) throw new Error(`${href}: unsupported link scheme`);
      if (href.startsWith("#")) {
        anchors.push({ from, href, slug, anchor: href.slice(1) });
        return href;
      }
      const page = pageLink.exec(href);
      if (page) {
        const [, target, anchor] = page;
        if (target !== "index" && !listed.includes(target)) throw new Error(`${href}: no such page`);
        if (anchor) anchors.push({ from, href, slug: target, anchor });
        return anchor ? `${address(target)}#${anchor}` : address(target);
      }
      const path = posix.normalize(posix.join("docs", href));
      const url = path.startsWith("..") ? undefined : context.file(path);
      if (url === undefined) throw new Error(`${href}: no such file`);
      return url;
    };
    try {
      const { markdown, ...page } = renderPage(readFileSync(join(dir, from), "utf8"), {
        link,
        highlight: context.highlight,
      });
      context.markdown?.(slug === "index" ? base : address(slug), markdown);
      return { ...page, slug };
    } catch (error) {
      throw new Error(`${from}: ${(error as Error).message}`);
    }
  };
  const intro = render("index");
  const pages = listed.map(render);
  const bySlug = new Map([intro, ...pages].map((page) => [page.slug, page]));
  for (const { from, href, slug, anchor } of anchors) {
    if (!bySlug.get(slug)!.ids.includes(anchor)) throw new Error(`${from}: ${href}: no such heading`);
  }
  return { intro, pages };
}

/**
 * Renders `index.md` and the section pages `NN-slug.md` in `dir`. A section's address is `base/slug`. Throws on the
 * first page that does not render, naming its file.
 */
export function loadPages(dir: string, base: string, context: Omit<Context, "section">): Pages {
  const names = readdirSync(dir)
    .filter((name) => /^\d+-[\w-]+\.md$/.test(name))
    .sort();
  const listed = names.map((name) => {
    const [, number, slug] = /^(\d+)-([\w-]+)\.md$/.exec(name)!;
    return { name, number: Number(number), slug };
  });
  const full: Context = {
    ...context,
    section: (number) => {
      const found = listed.find((s) => s.number === number);
      return found && `${base}/${found.slug}`;
    },
  };
  const render = (name: string, address: string) => {
    try {
      const { markdown, ...page } = renderPage(readFileSync(join(dir, name), "utf8"), full);
      context.markdown?.(address, markdown);
      return page;
    } catch (error) {
      throw new Error(`${name}: ${(error as Error).message}`);
    }
  };
  return {
    intro: render("index.md", base),
    sections: listed.map(({ name, number, slug }) => ({ ...render(name, `${base}/${slug}`), number, slug })),
  };
}
