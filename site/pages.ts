import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { Marked, type Tokens } from "marked";
import type { Pages, Rendered } from "./src/lib/pages.ts";

/** Reads source files and builds the links that a page points to. */
export type Context = {
  /** Returns the text of a file under `src/`, or undefined when there is none. */
  read: (path: string) => string | undefined;
  blob: (path: string, line?: number) => string;
  /** Returns the address of the page for section `number`, or undefined when there is none. */
  section: (number: number) => string | undefined;
};

const sourceRef = /^([\w/]+\.zig)(?::([\w.]+))?$/;
const sectionRef = /\bsection (\d+)\b/gi;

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
 * Renders a Markdown page to HTML. A code span or a link target that names a Zig file under `src/`, optionally with
 * `:symbol`, links to that file or line. "section 3" links to the page of section 3. Throws when a file, symbol or
 * section does not resolve.
 */
export function renderPage(markdown: string, context: Context): Rendered {
  let title = "";
  let inLink = false;
  const sourceUrl = (text: string) => {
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
      link({ href, tokens }: Tokens.Link) {
        const url = sourceUrl(href);
        const wasInLink = inLink;
        inLink = true;
        try {
          const body = this.parser.parseInline(tokens);
          const target = url ?? href;
          return `<a href="${escapeHtml(target)}">${body}</a>`;
        } finally {
          inLink = wasInLink;
        }
      },
      text(token: Tokens.Text | Tokens.Escape) {
        if ("tokens" in token && token.tokens) return this.parser.parseInline(token.tokens);
        const html = "escaped" in token && token.escaped ? token.text : escapeHtml(token.text);
        if (inLink) return html;
        return html.replace(sectionRef, (match, number: string) => {
          const href = context.section(Number(number));
          if (href === undefined) throw new Error(`${match}: no such section`);
          return `<a href="${escapeHtml(href)}">${match}</a>`;
        });
      },
      heading({ tokens, depth }: Tokens.Heading) {
        const plain = this.parser.parseInline(tokens, this.parser.textRenderer);
        if (depth === 1 && !title) title = plain;
        return `<h${depth} id="${slug(plain)}">${this.parser.parseInline(tokens)}</h${depth}>\n`;
      },
    },
  });
  const html = marked.parse(markdown, { async: false });
  return { title, html };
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
  const render = (name: string) => {
    try {
      return renderPage(readFileSync(join(dir, name), "utf8"), full);
    } catch (error) {
      throw new Error(`${name}: ${(error as Error).message}`);
    }
  };
  return {
    intro: render("index.md"),
    sections: listed.map(({ name, number, slug }) => ({ ...render(name), number, slug })),
  };
}
