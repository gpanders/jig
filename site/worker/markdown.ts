type Range = { type: string; subtype: string; q: number; index: number };

type Fetcher = { fetch: (input: Request | URL | string, init?: RequestInit) => Promise<Response> };

const markdownType = "text/markdown; charset=utf-8";

function parseAccept(accept: string): Range[] {
  const ranges: Range[] = [];
  for (const [index, entry] of accept.split(",").entries()) {
    const [media, ...params] = entry.split(";").map((part) => part.trim().toLowerCase());
    const [type, subtype] = media.split("/");
    if (!type || !subtype) continue;
    let q = 1;
    for (const param of params) {
      const [name, value] = param.split("=").map((part) => part.trim());
      if (name === "q") q = Number(value);
    }
    if (Number.isNaN(q)) continue;
    ranges.push({ type, subtype, q, index });
  }
  return ranges;
}

function specificity(range: Range, type: string, subtype: string): number {
  if (range.type === type && range.subtype === subtype) return 2;
  if (range.type === type && range.subtype === "*") return 1;
  if (range.type === "*" && range.subtype === "*") return 0;
  return -1;
}

/**
 * Returns the type in `available` that the Accept header `accept` prefers, as RFC 9110 defines. The most specific
 * range that matches a type sets its quality. Equal qualities go to the more specific match, then to the earlier
 * range, then to the earlier type. A missing or empty header accepts the first type. Returns undefined when no type
 * is acceptable.
 */
export function preferred(accept: string | null, available: string[]): string | undefined {
  if (!accept?.trim()) return available[0];
  const ranges = parseAccept(accept);
  let best: { type: string; q: number; specificity: number; index: number } | undefined;
  for (const candidate of available) {
    const [type, subtype] = candidate.split("/");
    let match: { q: number; specificity: number; index: number } | undefined;
    for (const range of ranges) {
      const level = specificity(range, type, subtype);
      if (level < 0) continue;
      if (!match || level > match.specificity) match = { q: range.q, specificity: level, index: range.index };
    }
    if (!match || match.q <= 0) continue;
    const better =
      !best ||
      match.q > best.q ||
      (match.q === best.q && match.specificity > best.specificity) ||
      (match.q === best.q && match.specificity === best.specificity && match.index < best.index);
    if (better) best = { type: candidate, ...match };
  }
  return best?.type;
}

function withVary(headers: Headers) {
  const vary = headers.get("Vary");
  const values = vary ? vary.split(",").map((value) => value.trim().toLowerCase()) : [];
  if (!values.includes("accept")) headers.set("Vary", vary ? `${vary}, Accept` : "Accept");
}

function markdownResponse(response: Response, vary: boolean): Response {
  const result = new Response(response.body, response);
  if (response.ok) result.headers.set("Content-Type", markdownType);
  if (vary) withVary(result.headers);
  return result;
}

/**
 * Serves a page as HTML or Markdown by the request's Accept header. A page's Markdown is the asset at its path
 * plus `.md`. An HTML response links to that asset when it exists. A request for a `.md` path gets the asset as
 * Markdown. Other requests go to `site`.
 */
export async function serveMarkdown(
  request: Request,
  assets: Fetcher,
  site: (request: Request) => Promise<Response>,
): Promise<Response> {
  const url = new URL(request.url);
  if (request.method !== "GET" && request.method !== "HEAD") return site(request);
  if (url.pathname.endsWith(".md")) return markdownResponse(await assets.fetch(request), false);
  const last = url.pathname.split("/").at(-1) ?? "";
  if (last.includes(".")) return site(request);

  const base = url.pathname.replace(/\/+$/, "");
  if (!base) return site(request);
  const sibling = new URL(`${base}.md`, url);
  const markdown = await assets.fetch(sibling, { method: request.method });
  const available = markdown.ok ? ["text/html", "text/markdown"] : ["text/html"];
  const choice = preferred(request.headers.get("Accept"), available);
  if (choice === "text/markdown") return markdownResponse(markdown, true);
  await markdown.body?.cancel();

  const response = await site(request);
  if (choice === undefined && response.ok) {
    const body = `Not Acceptable. Available types: ${available.join(", ")}.\n`;
    return new Response(request.method === "HEAD" ? null : body, {
      status: 406,
      headers: { "Content-Type": "text/plain; charset=utf-8", "Vary": "Accept", "Cache-Control": "no-store" },
    });
  }
  const result = new Response(response.body, response);
  withVary(result.headers);
  if (markdown.ok) result.headers.append("Link", `<${sibling.pathname}>; rel="alternate"; type="text/markdown"`);
  return result;
}
