import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

const { Connection } = await import("../src/connection.svelte.ts");
const { Conversions, Renders } = await import("../src/conversions.svelte.ts");
const { partTree } = await import("../src/parts.svelte.ts");
const { createBlockRenderer, useMarkdown } = await import("../src/render.ts");
import type { Colors } from "../src/conversions.svelte.ts";
import type { Available } from "$protocol";
useMarkdown(new WebAssembly.Module(readFileSync(new URL("../generated/markdown.wasm", import.meta.url))));

const listing = (...languages: string[]) =>
  [{ name: "convert", params: [{ name: "lang", options: languages.map((label) => ({ label, detail: "", value: null })) }] }] as unknown as Available[];

const dark: Colors = { theme_mode: "dark", roles: { normal: "#eeeeee" } };

function setup() {
  const sent: { params: any; done: (result: unknown, error?: unknown) => unknown }[] = [];
  const request = ((_method: string, params: any, done: any) => sent.push({ params, done })) as any;
  const state = { live: true };
  const conversions = new Conversions(request, () => state.live);
  conversions.listed(listing("dot"));
  const block = (text: string, colors = dark) => ({ agent: "s1", language: "dot", text, colors });
  return { sent, state, conversions, block };
}

const svg = { mime: "image/svg+xml", data: "<svg/>" };
const table = { id: "c1", mime: "text/csv" };
const rows = { mime: "text/csv", value: "a,b", bytes: 3 };
const drawing = { mime: "image/svg+xml", value: "<svg/>", bytes: 6 };
const light: Colors = { theme_mode: "light", roles: {} };

test("equal code blocks share one convert request and its cached result", () => {
  const { sent, conversions, block } = setup();
  const got: unknown[] = [];
  conversions.convert(block("a"), (render) => got.push(render));
  conversions.convert(block("a"), (render) => got.push(render));
  assert.deepEqual(sent.map(({ params }) => params), [
    { agent: "s1", name: "convert", args: { lang: "dot", data: "a", options: dark } },
  ]);
  assert.equal(sent[0].done(svg), true);
  conversions.convert(block("a"), (render) => got.push(render));
  assert.deepEqual(got, [svg, svg, svg]);
  const warm: Colors = { theme_mode: "dark", roles: { normal: "#e8e4da" } };
  conversions.convert(block("a", warm), () => {});
  assert.deepEqual(sent[1].params.args.options, warm);
});

test("at most four convert requests are open, and a canceled one is not sent", () => {
  const { sent, conversions, block } = setup();
  const cancels = [..."abcdef"].map((text) => conversions.convert(block(text), () => {}));
  assert.equal(sent.length, 4);
  cancels[4]();
  sent[0].done(null);
  assert.deepEqual(sent.map(({ params }) => params.args.data), ["a", "b", "c", "d", "f"]);
});

test("a failed convert request is not cached, and a null result is", () => {
  const { sent, conversions, block } = setup();
  const got: unknown[] = [];
  const convert = () => conversions.convert(block("a"), (render) => got.push(render));
  convert();
  sent[0].done(undefined, { code: "busy" });
  convert();
  sent[1].done(null);
  convert();
  assert.deepEqual(got, [undefined, null, null]);
  assert.equal(sent.length, 2);
});

test("new converters discard cached and pending renders", () => {
  const { sent, conversions, block } = setup();
  const got: unknown[] = [];
  conversions.convert(block("a"), () => {});
  sent[0].done(svg);
  conversions.convert(block("b"), (render) => got.push(render));
  const { generation, languages } = conversions;
  conversions.listed(listing("DOT"));
  assert.equal(conversions.languages, languages);
  assert.equal(conversions.generation, generation);
  conversions.listed(listing("dot", "d2"));
  assert.notEqual(conversions.generation, generation);
  sent[1].done(svg);
  assert.deepEqual(got, []);
  conversions.convert(block("a"), () => {});
  assert.equal(sent.length, 3);
});

test("no convert request is sent while the core is not attached", () => {
  const { sent, state, conversions, block } = setup();
  state.live = false;
  conversions.convert(block("a"), () => {});
  assert.equal(sent.length, 0);
});

test("a connection reads the convertible languages from an action list of any agent", () => {
  const connection = new Connection((() => 0) as any, { panes: () => [], focused: () => undefined });
  connection.handle({ method: "actions", agent: "s1", params: listing("dot", "Graphviz") } as any);
  assert.deepEqual([...connection.conversions.languages], ["dot", "graphviz"]);
});

test("only code blocks in a convertible language are marked for conversion", () => {
  const languages = new Set(["dot"]);
  const render = createBlockRenderer();
  const block = (text: string, listed?: Set<string>) => render(text, false, listed).join("");
  assert.doesNotMatch(block("```dot\na\n```"), /jig-diagram/);
  assert.match(block("```DOT\na\n```", languages), /^<jig-diagram lang="dot"><pre>.*a\n<\/code><\/pre><\/jig-diagram>$/s);
  assert.match(block("- item\n\n  ```dot\n  a\n  ```", languages), /<jig-diagram lang="dot"><pre>/);
  assert.doesNotMatch(block("```js\na\n```", languages), /jig-diagram/);
});

test("a code block without its closing fence is marked as partial", () => {
  const languages = new Set(["dot"]);
  const render = createBlockRenderer();
  assert.match(render("```dot\na\n", false, languages)[0], /^<jig-diagram lang="dot" partial>/);
  assert.match(render("```dot\na\n```", false, languages)[0], /^<jig-diagram lang="dot">/);
});

test("parts with the same deferred content share one request and its cached result", () => {
  const { sent, conversions } = setup();
  const got: unknown[] = [];
  conversions.read(table, dark, (result) => got.push(result));
  conversions.read(table, dark, (result) => got.push(result));
  assert.deepEqual(sent.map(({ params }) => params), [{ id: "c1", options: dark }]);
  sent[0].done(drawing);
  conversions.read(table, dark, (result) => got.push(result));
  assert.deepEqual(got, [drawing, drawing, drawing]);
  assert.equal(sent.length, 1);
});

test("new colors or converters request converted content again but not a source", () => {
  const { sent, conversions } = setup();
  const got: unknown[] = [];
  conversions.read(table, dark, () => {});
  sent[0].done(rows);
  const graph = { id: "c2", mime: "text/vnd.graphviz" };
  conversions.read(graph, dark, () => {});
  sent[1].done(drawing);
  conversions.read(table, light, (result) => got.push(result));
  conversions.read(graph, light, () => {});
  assert.deepEqual(got, [rows]);
  assert.equal(sent.length, 3);
  conversions.renew();
  conversions.read(table, light, (result) => got.push(result));
  conversions.read(graph, dark, () => {});
  assert.deepEqual(got, [rows, rows]);
  assert.equal(sent.length, 4);
});

test("a part keeps its old content until the new content arrives", () => {
  const renders = new Renders();
  const part = (id: string) => ({ bundle: { "text/plain": "[text/csv]" }, deferred: { id, mime: "text/csv", bytes: 3 } });
  const shown = (id: string) => renders.shown("k", part(id)).bundle;
  assert.deepEqual(shown("c1"), { "text/plain": "[text/csv]" });
  renders.settle("k", "c1", rows);
  assert.deepEqual(shown("c1"), { "text/csv": "a,b" });
  assert.deepEqual(shown("c2"), { "text/csv": "a,b" });
  renders.settle("k", "c2", null);
  assert.deepEqual(shown("c2"), { "text/plain": "[text/csv]" });
  assert.deepEqual(renders.shown("k", { bundle: { "text/plain": "now" } }).bundle, { "text/plain": "now" });
});

test("a failed request keeps the content of the same part version and drops older content", () => {
  const renders = new Renders();
  const part = (id: string) => ({ bundle: {}, deferred: { id, mime: "text/csv", bytes: 3 } });
  renders.settle("k", "c1", rows);
  renders.settle("k", "c1", undefined);
  assert.deepEqual(renders.shown("k", part("c1")).bundle, { "text/csv": "a,b" });
  renders.settle("k", "c2", undefined);
  assert.deepEqual(renders.shown("k", part("c2")).bundle, {});
});

test("a part that leaves the body does not show its old content when its key returns", () => {
  const renders = new Renders();
  const part = (id: string) => ({ id, bundle: {}, deferred: { id: `content-${id}`, mime: "text/csv", bytes: 3 } });
  const [a, b] = partTree([part("a"), { parts: [part("b")] }]);
  const nested = b.children[0];
  renders.settle(a.key, "content-a", rows);
  renders.settle(nested.key, "content-b", rows);
  renders.retain([{ ...part("c") }, { parts: [part("b")] }]);
  assert.deepEqual(renders.shown(a.key, a.part).bundle, {});
  assert.deepEqual(renders.shown(nested.key, nested.part).bundle, { "text/csv": "a,b" });
});

test("deferred images and pages keep a caption but not a placeholder", () => {
  const renders = new Renders();
  renders.settle("k", "c1", drawing);
  const shown = (text: string) =>
    renders.shown("k", { bundle: { "text/plain": text, "text/csv": "a,b" }, deferred: { id: "c1", mime: "text/csv", bytes: 3 } }).bundle;
  assert.deepEqual(shown("Sales"), { "text/plain": "Sales", "image/svg+xml": "<svg/>" });
  assert.deepEqual(shown("[text/csv]"), { "image/svg+xml": "<svg/>" });
});
