import assert from "node:assert/strict";
import { test } from "node:test";
import type { Job } from "$protocol";
import { Display, Transcript, liveOutput, type TranscriptMessage } from "../src/transcript/model.svelte.ts";

Object.assign(globalThis, {
  hljs: {
    getLanguage: (lang: string) => (lang === "xml" ? {} : undefined),
    highlight: (code: string) => ({ value: code }),
  },
});

const { bundleView, inputArgs, isFrameFillSurface, wrapArtifactDocument, wrapStandaloneTabDocument } = await import("../src/render.ts");

const host = { running: () => false, fetch: () => {} };

test("incoming agent messages fold independently in live and replayed transcripts", () => {
  const incoming = { origin: "agent", name: "", from_agent: "s/1", text: "another message", time: 3 } as const;
  const messages: TranscriptMessage[] = [
    { method: "user_message", params: { id: null, queue_ref: null, queued: false, text: "human prompt", time: 1, occurrences: [], payloads: [] } },
    { method: "post", params: { ...incoming, text: "**first**\n\nlast", time: 2 } },
    { method: "post", params: incoming },
    { method: "post", params: { origin: "agent", name: "ci.done", from_agent: "s/1", text: "green", time: 4 } },
    { method: "post", params: { origin: "client", name: "", from_agent: "", text: "external note", time: 5 } },
  ];
  for (const replay of [false, true]) {
    const transcript = new Transcript(host);
    if (replay) transcript.handle({ method: "replay_started", params: { from: 0, to: 60, last: 60 } });
    for (const message of messages) transcript.handle(message);
    if (replay) transcript.handle({ method: "replay_ended", params: { from: 0, to: 60, last: 60 } });
    const [human, first, second, named, external] = transcript.items;
    assert.ok(human.kind === "user" && human.from === "" && human.text === "human prompt");
    assert.ok(first.kind === "user" && first.from === "s/1" && first.time === 2);
    assert.ok(second.kind === "user" && second.from === "s/1");
    assert.equal(first.open, false);
    assert.equal(second.open, false);
    first.open = true;
    transcript.handle({ method: "post", params: { ...incoming, text: "new message", time: 6 } });
    assert.equal(first.open, true);
    assert.equal(second.open, false);
    assert.equal(first.text, "**first**\n\nlast");
    assert.ok(named.kind === "post" && named.label === "ci.done");
    assert.ok(external.kind === "post" && external.label === "client");
  }
});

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

test("the typed text joins the arguments of an input's action", () => {
  assert.deepEqual(inputArgs({ action: "review.ask" }, "hi"), { text: "hi" });
  const input = { action: "review.ask", field: "question", args: { rev: 3, question: "old" } };
  assert.deepEqual(inputArgs(input, "hi"), { rev: 3, question: "hi" });
});

test("bundleView shows an input and falls back to text when it has no action", () => {
  const view = bundleView({
    "application/vnd.jig.input+json": {
      action: "review.ask",
      placeholder: "Type a question",
      label: "Send",
      field: "question",
      args: { surface_id: "s1" },
    },
    "text/plain": "fallback",
  }, true);
  assert.deepEqual(view, {
    input: {
      action: "review.ask",
      placeholder: "Type a question",
      label: "Send",
      field: "question",
      args: { surface_id: "s1" },
    },
  });

  const badView = bundleView({
    "application/vnd.jig.input+json": { action: "" },
    "text/plain": "fallback",
  }, true);
  assert.deepEqual(badView, { text: "fallback" });
});

test("isFrameFillSurface enables full-height fill for a frame alone or paired with input parts", () => {
  const frameNode = {
    key: "thread",
    foldable: false,
    part: { bundle: { "text/html": "<p>thread</p>" } },
    children: [],
  };
  const inputNode = {
    key: "reply",
    foldable: false,
    part: { bundle: { "application/vnd.jig.input+json": { action: "chat.send", label: "Send" } } },
    children: [],
  };
  const mdNode = {
    key: "notes",
    foldable: false,
    part: { bundle: { "text/markdown": "extra notes" } },
    children: [],
  };

  assert.equal(isFrameFillSurface([frameNode]), true);
  assert.equal(isFrameFillSurface([frameNode, inputNode]), true);
  assert.equal(isFrameFillSurface([inputNode, frameNode, inputNode]), true);
  assert.equal(isFrameFillSurface([inputNode]), false);
  assert.equal(isFrameFillSurface([frameNode, frameNode]), false);
  assert.equal(isFrameFillSurface([frameNode, mdNode]), false);
  assert.equal(isFrameFillSurface([{ ...frameNode, foldable: true }, inputNode]), false);
  assert.equal(isFrameFillSurface([frameNode, { ...inputNode, foldable: true }]), false);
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
    params: { call_id: "c1", name: "read", summary: { text: "a.zig" }, body: [] },
  });
  transcript.handle({
    method: "display",
    params: {
      parts: [{ title: { text: "Diagram", runs: [] }, bundle: { "text/html": "<h1>Diagram</h1>", "text/plain": "Diagram" } }],
      time: 1234,
    },
  });
  transcript.handle({
    method: "tool_call",
    params: { call_id: "c2", name: "read", summary: { text: "b.zig" }, body: [] },
  });

  assert.equal(transcript.items.length, 3);
  assert.equal(transcript.items[0].kind, "tool");
  assert.ok(transcript.items[1] instanceof Display);
  assert.equal(transcript.items[1].open, true);
  assert.equal(transcript.items[1].time, 1234);
  assert.equal(transcript.items[2].kind, "tool");

  transcript.clear();
  transcript.handle({ method: "replay_started", params: { from: 0, to: 60, last: 60 } });
  transcript.handle({
    method: "display",
    params: { parts: [{ title: { text: "Replayed", runs: [] }, bundle: { "text/plain": "Body" } }], time: 5000 },
  });
  transcript.handle({ method: "replay_ended", params: { from: 0, to: 60, last: 60 } });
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
    params: { call_id: "c1", parent: null, name: "display", summary: { text: "", runs: [] }, body: [], streaming: true },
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
      call_id: "c1",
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
    params: { call_id: "c2", parent: null, name: "status", summary: { text: "", runs: [] }, body: [], streaming: true },
  });
  assert.equal(transcript.items.length, 1);
  assert.equal(transcript.items[0].kind, "group");

  transcript.handle({ method: "stream_discarded", params: { text: 0, thinking: 0, calls: ["c2"] } });
  assert.equal(transcript.items.length, 1);
  assert.equal(transcript.items[0].kind, "tool");
  if (transcript.items[0].kind === "tool") assert.equal(transcript.items[0].call.call_id, "c1");
  transcript.dispose();
});

test("Transcript counts display, post, and non-empty reply as new output", () => {
  const transcript = new Transcript({ running: () => false });
  assert.equal(transcript.outputs, 0);
  transcript.handle({
    method: "display",
    params: { parts: [{ title: { text: "Chart", runs: [] }, bundle: { "text/plain": "ok" } }], time: 1 },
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

test("Transcript refresh replay keeps items visible, preserves unchanged objects, and avoids resetting scroll", () => {
  const transcript = new Transcript({ running: () => false });
  const empty = { text: "", spans: [] };
  const replay = (messages: Parameters<Transcript["handle"]>[0][], from = 0) => {
    transcript.handle({ method: "replay_started", params: { from, to: 60, last: 60 } });
    for (const msg of messages) transcript.handle(msg);
    transcript.handle({ method: "replay_ended", params: { from, to: 60, last: 60 } });
  };

  const base: Parameters<Transcript["handle"]>[0][] = [
    { method: "user_message", params: { id: 0, queue_ref: null, queued: false, text: "hello", time: 1000, occurrences: [], payloads: [] } },
    { method: "tool_call", params: { id: 1, call_id: "c1", parent: null, name: "read", summary: empty, body: [] } },
    { method: "tool_result", params: { id: 2, call_id: "c1", is_error: false, summary: empty, body: [], time: 1001, elapsed_ms: 5 } },
    { method: "reply", params: { id: 3, text: "world", thinking: "", time: 1002 } },
  ];
  replay(base);
  const before = [...transcript.items];
  const resetsBefore = transcript.resets;
  const outputsBefore = transcript.outputs;
  const toolBefore = transcript.tools.get("c1")!;
  toolBefore.open = true;

  transcript.handle({ method: "replay_started", params: { from: 0, to: 60, last: 60 } });
  assert.equal(transcript.items.length, before.length);
  assert.equal(transcript.replaying, false);
  for (const msg of base) transcript.handle(msg);
  transcript.handle({ method: "replay_ended", params: { from: 0, to: 60, last: 60 } });

  assert.equal(transcript.resets, resetsBefore);
  assert.equal(transcript.outputs, outputsBefore);
  assert.equal(transcript.items.length, before.length);
  for (let i = 0; i < before.length; i++) assert.equal(transcript.items[i], before[i]);
  assert.equal(transcript.tools.get("c1")?.open, true);
  transcript.dispose();
});

test("Transcript refresh replay preserves loaded older pages and appends new output", () => {
  const transcript = new Transcript(host);
  const recent: Parameters<Transcript["handle"]>[0][] = [
    { method: "user_message", params: { id: 10, queue_ref: null, queued: false, text: "recent q", time: 2000, occurrences: [], payloads: [] } },
    { method: "reply", params: { id: 11, text: "recent a", thinking: "", time: 2001 } },
  ];
  transcript.handle({ method: "replay_started", params: { from: 10, to: 60, last: 60 } });
  for (const msg of recent) transcript.handle(msg);
  transcript.handle({ method: "replay_ended", params: { from: 10, to: 60, last: 60 } });

  transcript.load({ to: 9 });
  transcript.handle({ method: "replay_started", params: { from: 0, to: 9, last: 60 } });
  transcript.handle({ method: "user_message", params: { id: 0, queue_ref: null, queued: false, text: "older q", time: 1000, occurrences: [], payloads: [] } });
  transcript.handle({ method: "reply", params: { id: 1, text: "older a", thinking: "", time: 1001 } });
  transcript.handle({ method: "replay_ended", params: { from: 0, to: 9, last: 60 } });

  const before = [...transcript.items];
  const resetsBefore = transcript.resets;
  const outputsBefore = transcript.outputs;

  transcript.handle({ method: "replay_started", params: { from: 10, to: 60, last: 60 } });
  for (const msg of recent) transcript.handle(msg);
  transcript.handle({ method: "user_message", params: { id: 12, queue_ref: null, queued: false, text: "newest q", time: 3000, occurrences: [], payloads: [] } });
  transcript.handle({ method: "reply", params: { id: 13, text: "newest a", thinking: "", time: 3001 } });
  transcript.handle({ method: "replay_ended", params: { from: 10, to: 60, last: 60 } });

  assert.equal(transcript.resets, resetsBefore);
  assert.ok(transcript.outputs > outputsBefore);
  assert.equal(transcript.items.length, before.length + 2);
  for (let i = 0; i < before.length; i++) assert.equal(transcript.items[i], before[i]);
  assert.equal(transcript.items[before.length].kind, "user");
  assert.equal(transcript.items[before.length + 1].kind, "assistant");
  transcript.dispose();
});

test("Transcript refresh replay carries open state on updated tool calls and swaps diverged transcripts atomically", () => {
  const transcript = new Transcript({ running: () => false });
  const empty = { text: "", spans: [] };

  transcript.handle({ method: "replay_started", params: { from: 0, to: 60, last: 60 } });
  transcript.handle({ method: "user_message", params: { id: 0, queue_ref: null, queued: false, text: "run", time: 1000, occurrences: [], payloads: [] } });
  transcript.handle({ method: "tool_call", params: { id: 1, call_id: "c1", parent: null, name: "bash", summary: empty, body: [] } });
  transcript.handle({ method: "tool_started", params: { call_id: "c1", started_ms: 1001, actions: [] } });
  transcript.handle({ method: "replay_ended", params: { from: 0, to: 60, last: 60 } });

  const userBefore = transcript.items[0];
  transcript.tools.get("c1")!.open = true;
  const resetsBefore = transcript.resets;

  transcript.handle({ method: "replay_started", params: { from: 0, to: 60, last: 60 } });
  transcript.handle({ method: "user_message", params: { id: 0, queue_ref: null, queued: false, text: "run", time: 1000, occurrences: [], payloads: [] } });
  transcript.handle({ method: "tool_call", params: { id: 1, call_id: "c1", parent: null, name: "bash", summary: empty, body: [] } });
  transcript.handle({ method: "tool_started", params: { call_id: "c1", started_ms: 1001, actions: [] } });
  transcript.handle({ method: "tool_result", params: { id: 2, call_id: "c1", is_error: false, summary: empty, body: [], time: 1005, elapsed_ms: 4 } });
  transcript.handle({ method: "reply", params: { id: 6, text: "done", thinking: "", time: 1006 } });
  transcript.handle({ method: "replay_ended", params: { from: 0, to: 60, last: 60 } });

  assert.equal(transcript.resets, resetsBefore);
  assert.equal(transcript.items[0], userBefore);
  assert.equal(transcript.items.length, 3);
  const updatedTool = transcript.tools.get("c1")!;
  assert.equal(updatedTool.state, "done");
  assert.equal(updatedTool.open, true);
  assert.equal(transcript.items[1], updatedTool);

  transcript.handle({ method: "replay_started", params: { from: 0, to: 60, last: 60 } });
  assert.equal(transcript.items.length, 3);
  transcript.handle({ method: "compaction", params: { tokens_before: 100000, tokens_after: 20000, elapsed_ms: 1000 } });
  transcript.handle({ method: "user_message", params: { id: 20, queue_ref: null, queued: false, text: "after", time: 2000, occurrences: [], payloads: [] } });
  transcript.handle({ method: "replay_ended", params: { from: 0, to: 60, last: 60 } });

  assert.equal(transcript.resets, resetsBefore);
  assert.equal(transcript.items.length, 2);
  assert.equal(transcript.items[0].kind, "divider");
  assert.equal(transcript.items[1].kind, "user");
  transcript.dispose();
});

test("refresh replay keeps agent messages open among rebuilt items", () => {
  const prompt: TranscriptMessage = { method: "user_message", params: { id: 0, queue_ref: null, queued: false, text: "run", time: 1000, occurrences: [], payloads: [] } };
  const post = { origin: "agent", name: "", from_agent: "s/1", text: "status update", time: 1002 } as const;
  const messages: TranscriptMessage[] = [
    { method: "reply", params: { id: 1, text: "working", thinking: "", time: 1001 } },
    { method: "post", params: { ...post, id: 2 } },
    { method: "post", params: { ...post, id: 3 } },
  ];
  const replay = (transcript: Transcript, entries: readonly TranscriptMessage[]) => {
    transcript.handle({ method: "replay_started", params: { from: 0, to: 60, last: 60 } });
    for (const entry of entries) transcript.handle(entry);
    transcript.handle({ method: "replay_ended", params: { from: 0, to: 60, last: 60 } });
  };

  for (const replaceAll of [false, true]) {
    const transcript = new Transcript(host);
    replay(transcript, [prompt, ...messages]);
    const previous = transcript.items[3];
    assert.ok(previous.kind === "user" && previous.from === "s/1");
    previous.open = true;

    const updated: TranscriptMessage[] = [
      { method: "user_message", params: { id: 0, queue_ref: null, queued: false, text: replaceAll ? "retry" : "run", time: 1000, occurrences: [], payloads: [] } },
      { method: "reply", params: { id: 1, text: "finished", thinking: "", time: 1001 } },
      { method: "post", params: { ...post, id: 2 } },
      { method: "post", params: { ...post, id: 3 } },
      { method: "post", params: { ...post, id: 4, time: 1003 } },
    ];
    replay(transcript, updated);
    const rebuilt = transcript.items.filter((item) => item.kind === "user" && item.from);
    assert.equal(rebuilt[1], previous);
    assert.deepEqual(rebuilt.map((item) => item.kind === "user" && item.open), [false, true, false]);

    const fresh = new Transcript(host);
    replay(fresh, updated);
    const freshPosts = fresh.items.filter((item) => item.kind === "user" && item.from);
    assert.deepEqual(freshPosts.map((item) => item.kind === "user" && item.open), [false, false, false]);
    transcript.dispose();
    fresh.dispose();
  }
});

test("refresh replay treats repeated agent text at a new time as a new message", () => {
  const transcript = new Transcript(host);
  const post = { origin: "agent", name: "", from_agent: "s/1", text: "status update", time: 1000 } as const;
  transcript.handle({ method: "post", params: post });
  const previous = transcript.items[0];
  assert.ok(previous.kind === "user");
  previous.open = true;

  transcript.handle({ method: "replay_started", params: { from: 0, to: 60, last: 60 } });
  transcript.handle({ method: "post", params: { ...post, time: 1001 } });
  transcript.handle({ method: "replay_ended", params: { from: 0, to: 60, last: 60 } });
  const replacement = transcript.items[0];
  assert.ok(replacement.kind === "user");
  assert.equal(replacement.time, 1001);
  assert.equal(replacement.open, false);
  transcript.dispose();
});

test("a call shows its streamed output while it or its job runs, and its result after that", () => {
  const transcript = new Transcript({ running: () => false });
  const empty = { text: "", spans: [] };
  const body = [{ bundle: { "text/plain": "result" } }];
  transcript.handle({ method: "tool_call", params: { id: 1, call_id: "c1", parent: null, name: "bash", summary: empty, body: [] } });
  transcript.handle({ method: "tool_started", params: { call_id: "c1", started_ms: 1, actions: [] } });
  transcript.handle({ method: "tool_output", params: { call_id: "c1", text: "streamed" } });
  const tool = transcript.tools.get("c1")!;
  tool.sync();
  assert.equal(liveOutput(new Map(), tool), "streamed");

  transcript.handle({ method: "tool_result", params: { id: 2, call_id: "c1", is_error: false, summary: empty, body, time: 2, elapsed_ms: 1 } });
  assert.equal(liveOutput(new Map(), tool), "");

  const shown = (job: object) => liveOutput(new Map([["s1/1", { id: "s1/1", call_id: "c1", ...job } as unknown as Job]]), tool);
  assert.equal(shown({ status: null, result: [] }), "streamed");
  assert.equal(shown({ status: "ok", result: body }), "");
  assert.equal(shown({ status: "ok", result: [] }), "streamed");
  transcript.dispose();
});

test("Transcript refresh replay matches live-streamed items against replayed journal records", () => {
  const transcript = new Transcript({ running: () => false });
  const empty = { text: "", spans: [] };
  const body = [{ bundle: { "text/plain": "line 1\nline 2\n" } }];

  transcript.handle({ method: "user_message", params: { id: 0, queue_ref: null, queued: false, text: "run", time: 1000, occurrences: [], payloads: [] } });
  transcript.handle({ method: "tool_call", params: { id: 1, call_id: "c1", parent: null, name: "bash", summary: empty, body: [] } });
  transcript.handle({ method: "tool_started", params: { call_id: "c1", started_ms: 1001, actions: [] } });
  transcript.handle({ method: "tool_output", params: { call_id: "c1", text: "line 1\nline 2\n" } });
  transcript.handle({ method: "tool_result", params: { id: 2, call_id: "c1", is_error: false, summary: empty, body, time: 1050, elapsed_ms: 49 } });
  transcript.handle({ method: "reply_started", params: { time: 1051 } });
  transcript.handle({ method: "text_delta", params: "done" });
  transcript.handle({ method: "reply_finished", params: { id: 3 } });
  transcript.endTurn();

  const before = [...transcript.items];
  const resetsBefore = transcript.resets;
  const placedBefore = transcript.placed;

  transcript.handle({ method: "replay_started", params: { from: 0, to: 60, last: 60 } });
  transcript.handle({ method: "user_message", params: { id: 0, queue_ref: null, queued: false, text: "run", time: 1000, occurrences: [], payloads: [] } });
  transcript.handle({ method: "tool_call", params: { id: 1, call_id: "c1", parent: null, name: "bash", summary: empty, body: [] } });
  transcript.handle({ method: "tool_result", params: { id: 2, call_id: "c1", is_error: false, summary: empty, body, time: 1050, elapsed_ms: 49 } });
  transcript.handle({ method: "reply", params: { id: 3, text: "done", thinking: "", time: 1090 } });
  transcript.handle({ method: "replay_ended", params: { from: 0, to: 60, last: 60 } });

  assert.equal(transcript.resets, resetsBefore);
  assert.equal(transcript.placed, placedBefore);
  assert.equal(transcript.items.length, before.length);
  for (let i = 0; i < before.length; i++) assert.equal(transcript.items[i], before[i]);
  transcript.dispose();
});
