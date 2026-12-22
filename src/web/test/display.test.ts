import assert from "node:assert/strict";
import { test } from "node:test";
import { Display, Transcript } from "../src/transcript/model.svelte.ts";

Object.assign(globalThis, {
  markdownit: () => {
    const md = { disable: () => md, render: (s: string) => s, renderer: { rules: {} } };
    return md;
  },
  hljs: {
    getLanguage: (lang: string) => (lang === "xml" ? {} : undefined),
    highlight: (code: string) => ({ value: code }),
  },
});

const { bundleView, wrapArtifactDocument, wrapStandaloneTabDocument } = await import("../src/render.ts");

const host = { running: () => false, fetch: () => {} };

test("bundleView renders text/html as sandboxed frame only when interactive is true", () => {
  const bundle = { "text/html": "<h1>Chart</h1>", "text/plain": "Chart summary" };

  const inTool = bundleView(bundle, false);
  assert.ok(inTool && "html" in inTool);
  assert.ok(!("frame" in inTool));

  const inDisplay = bundleView(bundle, true);
  assert.deepEqual(inDisplay, { frame: "<h1>Chart</h1>", caption: "Chart summary", kind: "html" });

  const svgBundle = { "image/svg+xml": "<svg><circle r='5'/></svg>", "text/plain": "Dot" };
  const svgTool = bundleView(svgBundle, false);
  assert.ok(svgTool && "image" in svgTool);
  assert.ok(svgTool.image.startsWith("data:image/svg+xml;charset=utf-8,"));

  const svgDisplay = bundleView(svgBundle, true);
  assert.deepEqual(svgDisplay, { frame: "<svg><circle r='5'/></svg>", caption: "Dot", kind: "svg" });

  const multiHtml = {
    "text/html": "<h1>Dashboard</h1>",
    "application/vnd.jig.segments+json": { text: "TUI view", runs: [] },
    "text/plain": "Dashboard caption",
  };
  assert.deepEqual(bundleView(multiHtml, true), {
    frame: "<h1>Dashboard</h1>",
    caption: "Dashboard caption",
    kind: "html",
  });
  assert.deepEqual(bundleView(multiHtml, false), { block: { text: "TUI view", runs: [] } });

  const multiSvg = {
    "image/svg+xml": "<svg><rect/></svg>",
    "application/vnd.jig.segments+json": { text: "TUI svg", runs: [] },
    "text/plain": "SVG caption",
  };
  assert.deepEqual(bundleView(multiSvg, true), {
    frame: "<svg><rect/></svg>",
    caption: "SVG caption",
    kind: "svg",
  });
  assert.deepEqual(bundleView(multiSvg, false), { block: { text: "TUI svg", runs: [] } });

  const withDiff = {
    "text/x-diff": "@@ -1,1 +1,1 @@\n-a\n+b\n",
    "text/html": "<h1>Dashboard</h1>",
    "application/vnd.jig.segments+json": { text: "TUI view", runs: [] },
  };
  const diffView = bundleView(withDiff, true);
  assert.ok(diffView && "html" in diffView);
});

test("wrapArtifactDocument handles fragments, full documents, script tags, nonces, and CSS sanitization", () => {
  const doc = wrapArtifactDocument("<h1>Hi</h1>", "html", "</script><evil>", {
    "--bg": "#111",
    "--fg": "#eee",
    "color-scheme": "dark",
    "--bad1": "red;}</style><script>evil()</script>",
    "--bad2": "blue/*unclosed",
  });
  assert.ok(doc.includes("--bg:#111;"));
  assert.ok(doc.includes("color-scheme:dark;"));
  assert.ok(!doc.includes("evil()"));
  assert.ok(!doc.includes("--bad2"));
  assert.ok(doc.includes("\\u003c/script>\\u003cevil>"));
  assert.ok(doc.includes("jig-artifact-height"));
  assert.ok(doc.includes("<h1>Hi</h1>"));

  const fragmentWithScriptTags = "<script>const s = '<head></body>'; const x = '$&';</script><div>ok</div>";
  const fragDoc = wrapArtifactDocument(fragmentWithScriptTags, "html", "n1", {});
  assert.ok(fragDoc.startsWith("<!doctype html><html><head>"));
  assert.ok(fragDoc.includes(fragmentWithScriptTags));

  const fullDoc = "<!doctype html><html><head><title>T</title></head><body><script>const x='</body>';</script><p>hi</p></body></html>";
  const wrappedFull = wrapArtifactDocument(fullDoc, "html", "n2", { "--bg": "#000" });
  const lastBodyIdx = wrappedFull.lastIndexOf("</body>");
  const bridgeIdx = wrappedFull.indexOf("jig-artifact-height");
  assert.ok(bridgeIdx > wrappedFull.indexOf("<p>hi</p>"));
  assert.ok(bridgeIdx < lastBodyIdx);

  const svgDoc = wrapArtifactDocument("<svg viewBox='0 0 10 10'/>", "svg", "svg-1", {});
  assert.ok(svgDoc.includes("<body><svg viewBox='0 0 10 10'/>"));
  assert.ok(svgDoc.includes('"svg-1"'));
  assert.ok(!svgDoc.includes("display:flex"));
});

test("wrapArtifactDocument injects window.jig bridge before body scripts and handles updates and actions", () => {
  const fragment = '<div id="out"></div><script>window.jig.onUpdate((d) => {});</script>';
  const wrapped = wrapArtifactDocument(fragment, "html", "nonce-42", { "--bg": "#111" });
  const jigIdx = wrapped.indexOf("window.jig");
  const userScriptIdx = wrapped.indexOf("window.jig.onUpdate((d) => {})");
  assert.ok(jigIdx > 0, "expected window.jig bridge in wrapped document");
  assert.ok(jigIdx < userScriptIdx, "window.jig must be defined before body scripts execute");
  assert.ok(wrapped.includes("jig-surface-update"));
  assert.ok(wrapped.includes("jig-action"));
  assert.ok(wrapped.includes("jig-action-result"));
  assert.ok(wrapped.includes("onUpdate"));
  assert.ok(wrapped.includes("action"));

  const fullDoc = "<!doctype html><html><head><title>Live</title><script>window.jig.onUpdate(render);</script></head><body><main></main></body></html>";
  const wrappedFull = wrapArtifactDocument(fullDoc, "html", "nonce-43", {});
  assert.ok(wrappedFull.indexOf("window.jig") < wrappedFull.indexOf("window.jig.onUpdate(render)"));
  assert.ok(wrappedFull.indexOf("jig-artifact-height") > wrappedFull.indexOf("<main></main>"));
  assert.ok(wrappedFull.indexOf("jig-artifact-height") < wrappedFull.lastIndexOf("</body>"));

  const standalone = wrapArtifactDocument(fragment, "html", "nonce-44", {}, false);
  assert.ok(!standalone.includes("jig-surface-update"));
  assert.ok(!standalone.includes("jig-action"));
});

test("wrapStandaloneTabDocument sandboxes the artifact iframe without blocking its scripts via inherited CSP", () => {
  const tab = wrapStandaloneTabDocument('<script>alert("hi")</script>', "html", { "--bg": "#222" }, 'My "Chart"');
  assert.ok(!tab.includes("script-src 'none'"));
  assert.ok(tab.includes('<iframe sandbox="allow-scripts"'));
  assert.ok(!tab.includes("allow-same-origin"));
  assert.ok(!tab.includes("jig-artifact-height"));
  assert.ok(tab.includes("My &quot;Chart&quot;"));
  assert.ok(tab.includes("&lt;script&gt;alert(&quot;hi&quot;)&lt;/script&gt;"));
});

test("Transcript handles live and replayed display items and breaks coalesced tool groups", () => {
  const transcript = new Transcript(host);
  transcript.handle({
    method: "tool_call",
    params: { id: "c1", name: "read", summary: { text: "a.zig" }, body: [] },
  });
  transcript.handle({
    method: "display",
    params: {
      parts: [{ title: "Diagram", bundle: { "text/html": "<h1>Diagram</h1>", "text/plain": "Diagram" } }],
      time: 1234,
    },
  });
  transcript.handle({
    method: "tool_call",
    params: { id: "c2", name: "read", summary: { text: "b.zig" }, body: [] },
  });

  assert.equal(transcript.items.length, 3);
  assert.equal(transcript.items[0].kind, "tool");
  assert.ok(transcript.items[1] instanceof Display);
  assert.equal(transcript.items[1].open, true);
  assert.equal(transcript.items[1].time, 1234);
  assert.equal(transcript.items[2].kind, "tool");

  transcript.clear();
  transcript.handle({ method: "replay_started", params: { prepend: false } });
  transcript.handle({
    method: "display",
    params: { parts: [{ title: "Replayed", bundle: { "text/plain": "Body" } }], time: 5000 },
  });
  transcript.handle({ method: "replay_ended", params: { cursor: null } });
  assert.equal(transcript.items.length, 1);
  assert.ok(transcript.items[0] instanceof Display);
  assert.equal(transcript.items[0].time, 5000);
  transcript.dispose();
});

test("Transcript shows a whole reply's thinking and text, and a post after it at once", () => {
  const transcript = new Transcript({ running: () => true, fetch: () => {} });
  transcript.handle({ method: "reply", params: { time: 20, thinking: "hm", text: "ok" } });
  transcript.handle({ method: "post", params: { name: "job_end", text: "job 1 ended", origin: "jig", from_agent: "", time: 21 } });
  assert.deepEqual(
    transcript.items.map((item) => item.kind),
    ["thinking", "assistant", "post"],
  );
  transcript.dispose();
});

test("Transcript updates a streaming tool_call in place and removes discarded calls on stream_discarded", () => {
  const transcript = new Transcript({ running: () => true, fetch: () => {} });
  transcript.handle({
    method: "tool_call",
    params: { id: "c1", parent: null, name: "display", summary: { text: "", runs: [] }, body: [], streaming: true },
  });
  transcript.handle({
    method: "tool_progress",
    params: { call_id: "c1", text: "generating… 4 KB", display: { text: "", runs: [] } },
  });
  assert.equal(transcript.items.length, 1);
  const first = transcript.items[0];
  assert.equal(first.kind, "tool");
  if (first.kind === "tool") {
    assert.equal(first.streaming, true);
    assert.equal(first.progress, "generating… 4 KB");
  }

  transcript.handle({
    method: "tool_call",
    params: {
      id: "c1",
      parent: null,
      name: "display",
      summary: { text: "walkthrough: Demo", runs: [] },
      body: [],
      streaming: false,
    },
  });
  assert.equal(transcript.items.length, 1);
  if (first.kind === "tool") {
    assert.equal(first.streaming, false);
    assert.equal(first.call.summary.text, "walkthrough: Demo");
    assert.equal(first.progress, "");
  }

  transcript.handle({
    method: "tool_call",
    params: { id: "c2", parent: null, name: "status", summary: { text: "", runs: [] }, body: [], streaming: true },
  });
  assert.equal(transcript.items.length, 1);
  assert.equal(transcript.items[0].kind, "group");

  transcript.handle({ method: "stream_discarded", params: { text: 0, thinking: 0, calls: ["c2"] } });
  assert.equal(transcript.items.length, 1);
  assert.equal(transcript.items[0].kind, "tool");
  if (transcript.items[0].kind === "tool") assert.equal(transcript.items[0].call.id, "c1");
  transcript.dispose();
});

test("Transcript counts display, post, and non-empty reply as new output", () => {
  const transcript = new Transcript({ running: () => false });
  assert.equal(transcript.outputs, 0);
  transcript.handle({
    method: "display",
    params: { parts: [{ title: "Chart", bundle: { "text/plain": "ok" } }], time: 1 },
  });
  assert.equal(transcript.outputs, 1);
  transcript.handle({
    method: "post",
    params: { text: "finished", origin: "agent", name: "", from_agent: "s/1", time: 2 },
  });
  assert.equal(transcript.outputs, 2);
  transcript.handle({
    method: "reply",
    params: { text: "hello", thinking: "", time: 3 },
  });
  assert.equal(transcript.outputs, 3);
  transcript.handle({
    method: "reply",
    params: { text: "   ", thinking: "hidden", time: 4 },
  });
  assert.equal(transcript.outputs, 3);
  transcript.dispose();
});
