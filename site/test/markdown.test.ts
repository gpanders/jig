import assert from "node:assert/strict";
import { test } from "node:test";
import { preferred, serveMarkdown } from "../worker/markdown.ts";

const both = ["text/html", "text/markdown"];

test("no Accept header gets the first type", () => {
  assert.equal(preferred(null, both), "text/html");
  assert.equal(preferred("", both), "text/html");
  assert.equal(preferred("*/*", both), "text/html");
});

test("the highest quality wins", () => {
  assert.equal(preferred("text/markdown", both), "text/markdown");
  assert.equal(preferred("text/html;q=0.5, text/markdown", both), "text/markdown");
  assert.equal(preferred("text/markdown;q=0.4, text/html;q=0.8", both), "text/html");
});

test("equal quality goes to the more specific range, then to client order", () => {
  assert.equal(preferred("text/markdown, text/html, */*", both), "text/markdown");
  assert.equal(preferred("text/*, text/markdown", both), "text/markdown");
  assert.equal(preferred("text/html, text/markdown", both), "text/html");
});

test("a specific range overrides a wildcard", () => {
  assert.equal(preferred("text/html;q=0, */*", both), "text/markdown");
  assert.equal(preferred("text/markdown;q=0, text/*;q=0.9", both), "text/html");
});

test("parameters, spaces, and case do not affect the match", () => {
  assert.equal(preferred("Text/Markdown ; charset=utf-8 ; q=0.9, text/html ;q=0.1", both), "text/markdown");
});

test("no acceptable type returns undefined", () => {
  assert.equal(preferred("application/pdf", both), undefined);
  assert.equal(preferred("text/markdown;q=0", ["text/html"]), undefined);
  assert.equal(preferred("text/markdown", ["text/html"]), undefined);
});

const pages: Record<string, string> = { "/docs/keys.md": "# Keys\n" };

const assets = {
  fetch: async (input: Request | URL | string, init?: RequestInit) => {
    const request = new Request(input, init);
    const path = new URL(request.url).pathname;
    const body = pages[path];
    if (body === undefined) return new Response("missing", { status: 404 });
    return new Response(request.method === "HEAD" ? null : body, { headers: { "Content-Type": "text/markdown" } });
  },
};

const site = async (request: Request) => {
  const path = new URL(request.url).pathname;
  if (path === "/docs/missing") return new Response("<h1>Not found</h1>", { status: 404, headers: { "Content-Type": "text/html" } });
  return new Response("<h1>Page</h1>", { headers: { "Content-Type": "text/html; charset=utf-8", "Vary": "Accept-Encoding" } });
};

const get = (path: string, accept?: string, method = "GET") =>
  serveMarkdown(new Request(`https://jig.test${path}`, { method, headers: accept ? { Accept: accept } : {} }), assets, site);

test("a page with a Markdown sibling serves Markdown to a client that prefers it", async () => {
  const response = await get("/docs/keys", "text/markdown, text/html, */*");
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("Content-Type"), "text/markdown; charset=utf-8");
  assert.equal(response.headers.get("Vary"), "Accept");
  assert.equal(await response.text(), "# Keys\n");
});

test("a page with a Markdown sibling serves HTML by default and links to the sibling", async () => {
  const response = await get("/docs/keys");
  assert.equal(response.headers.get("Content-Type"), "text/html; charset=utf-8");
  assert.equal(response.headers.get("Vary"), "Accept-Encoding, Accept");
  assert.equal(response.headers.get("Link"), '</docs/keys.md>; rel="alternate"; type="text/markdown"');
  assert.equal(await response.text(), "<h1>Page</h1>");
});

test("a trailing slash maps to the same sibling", async () => {
  const response = await get("/docs/keys/", "text/markdown");
  assert.equal(await response.text(), "# Keys\n");
});

test("a HEAD request for Markdown has the headers and no body", async () => {
  const response = await get("/docs/keys", "text/markdown", "HEAD");
  assert.equal(response.headers.get("Content-Type"), "text/markdown; charset=utf-8");
  assert.equal(await response.text(), "");
});

test("a page without a Markdown sibling serves HTML without a link", async () => {
  const response = await get("/docs/map", "text/markdown, text/html;q=0.5");
  assert.equal(response.headers.get("Content-Type"), "text/html; charset=utf-8");
  assert.equal(response.headers.get("Link"), null);
});

test("a request that accepts no available type gets 406 with the available types", async () => {
  const response = await get("/docs/map", "text/markdown");
  assert.equal(response.status, 406);
  assert.equal(response.headers.get("Vary"), "Accept");
  assert.match(await response.text(), /text\/html/);
  assert.equal((await get("/docs/keys", "application/pdf")).status, 406);
});

test("a missing page keeps its status whatever the Accept header", async () => {
  assert.equal((await get("/docs/missing", "text/markdown")).status, 404);
});

test("a Markdown file serves as UTF-8 Markdown whatever the Accept header", async () => {
  const response = await get("/docs/keys.md", "text/html");
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("Content-Type"), "text/markdown; charset=utf-8");
  assert.equal(await response.text(), "# Keys\n");
});
