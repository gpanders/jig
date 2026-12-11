import assert from "node:assert/strict";
import { afterEach, test } from "node:test";

const storage = new Map<string, string>();
Object.assign(globalThis, {
  markdownit: () => {
    const md = { disable: () => md, render: (s: string) => s, renderer: { rules: {} } };
    return md;
  },
  sessionStorage: {
    getItem: (key: string) => storage.get(key) ?? null,
    setItem: (key: string, value: string) => void storage.set(key, value),
    clear: () => storage.clear(),
  },
});

const { Connection } = await import("../src/connection.svelte.ts");
const { dialogsForPane } = await import("../src/dialog/scope.ts");
const { bundleView, extractSurfaceParts } = await import("../src/render.ts");
const { Workspace } = await import("../src/workspace.svelte.ts");
import type { Surface } from "../src/protocol.ts";

function makeWorkspace() {
  return new Workspace({
    open(id, host) {
      const connection = new Connection(() => Promise.resolve(null), host);
      connection.connecting = id;
      return connection;
    },
    close() {},
  });
}

function surfaceMsg(overrides: Partial<Surface> & { id: string }): { method: "surface_update"; params: Surface } {
  return {
    method: "surface_update",
    params: {
      id: overrides.id,
      agent: overrides.agent ?? "s1",
      title: overrides.title ?? overrides.id,
      parts: overrides.parts ?? [{ title: overrides.title ?? overrides.id, bundle: { "text/plain": "body" } }],
      actions: overrides.actions ?? [],
      version: overrides.version ?? 1,
      updated_ms: overrides.updated_ms ?? 1000,
    },
  };
}

afterEach(() => {
  storage.clear();
});

test("bundleView marks highlighted lines of a file and appends their notes", () => {
  const view = bundleView(
    { "text/plain": "const a = 1;\nconst b = 2;\nconst c = 3;\n" },
    false,
    { path: "/r/a.zig", start: 10, highlights: [{ start: 11, end: 11, note: "Key branch" }] },
  );
  assert.ok(view && "html" in view);
  assert.match(view.html, /class="line highlight"><span class="muted prefix">11  <\/span>/);
  assert.match(view.html, /class="code-note">Key branch<\/span>/);
});

test("bundleView hides a single file's diff headers and numbers each hunk's lines", () => {
  const diff = "--- /r/a.lua\n+++ /r/a.lua\n@@ -9,2 +9,2 @@\n keep\n--- old\n+new\n";
  const view = bundleView({ "text/x-diff": diff }, false, { path: "/r/a.lua" });
  assert.ok(view && "html" in view);
  assert.doesNotMatch(view.html, /\+\+\+/);
  assert.match(view.html, /@@ -9,2 \+9,2 @@/);
  assert.match(view.html, /class="line removed"><span class="muted prefix">10 <\/span>/);
  assert.match(view.html, /class="line added"><span class="muted prefix">10 <\/span>/);
});

test("bundleView prefers richer entries over a file plain caption", () => {
  const htmlView = bundleView(
    { "text/html": "<h1>Diagram</h1>", "text/plain": "Diagram caption" },
    true,
    { path: "/work/arch.html", start: 1 },
  );
  assert.ok(htmlView && "frame" in htmlView);
  assert.equal(htmlView.caption, "Diagram caption");

  const codeView = bundleView(
    { "text/x-zig": "const x = 1;\n", "text/plain": "caption" },
    false,
    { path: "/work/a.zig", start: 5, highlights: [{ start: 5, note: "entry" }] },
  );
  assert.ok(codeView && "html" in codeView);
  assert.match(codeView.html, /const/);
  assert.doesNotMatch(codeView.html, /caption/);
  assert.match(codeView.html, /class="code-note">entry<\/span>/);
});

test("surface_update auto-opens one companion split, preserves focus, reuses surface pane, and respects close", () => {
  const workspace = makeWorkspace();
  workspace.start("s1");
  const agentPane = workspace.focused!;
  const conn = workspace.connection("s1");

  conn.handle(surfaceMsg({ id: "walkthrough", title: "Loop.zig", version: 1 }));
  assert.equal(workspace.panesOf().length, 2);
  assert.equal(workspace.focused, agentPane);
  const surfacePane = workspace.panesOf().find((pane) => pane.surface === "walkthrough");
  assert.ok(surfacePane);
  assert.equal(surfacePane.feed, null);

  conn.handle(surfaceMsg({ id: "walkthrough", title: "core.zig", version: 2 }));
  assert.equal(workspace.panesOf().length, 2);
  assert.equal(conn.surfaces.get("walkthrough")?.version, 2);

  conn.handle(surfaceMsg({ id: "diagram", title: "Architecture", version: 1 }));
  assert.equal(workspace.panesOf().length, 2);
  assert.equal(surfacePane.surface, "diagram");

  conn.dialogs = [{ id: 1, agent: "s1", activity: "Approve", questions: [] }];
  const tabPanes = workspace.panesOf();
  assert.equal(dialogsForPane(surfacePane, tabPanes, surfacePane.id).length, 0);
  assert.equal(dialogsForPane(agentPane, tabPanes, surfacePane.id).length, 1);

  workspace.close(surfacePane.id);
  assert.equal(workspace.panesOf().length, 1);
  conn.handle(surfaceMsg({ id: "diagram", title: "Architecture v2", version: 2 }));
  assert.equal(workspace.panesOf().length, 1);

  workspace.openSurface("s1", "diagram");
  assert.equal(workspace.panesOf().length, 2);
  assert.equal(workspace.focused?.surface, "diagram");
});

test("workspace save and restore preserves open surface panes", () => {
  const first = makeWorkspace();
  first.start("s1");
  first.openSurface("s1", "walkthrough");
  first.save();

  const second = makeWorkspace();
  assert.equal(second.start("s1"), true);
  const panes = second.panesOf();
  assert.equal(panes.length, 2);
  assert.equal(panes.filter((pane) => pane.surface === "walkthrough").length, 1);
  assert.equal(panes.filter((pane) => pane.surface == null).length, 1);
});

test("workspace showSurface switches current-tab surface pane in place or splits when none is open", () => {
  const workspace = makeWorkspace();
  workspace.start("s1");
  const conn = workspace.connection("s1");

  conn.handle(surfaceMsg({ id: "walkthrough", title: "Loop.zig", version: 1, updated_ms: 1000 }));
  conn.handle(surfaceMsg({ id: "diff-demo", title: "Diff", version: 1, updated_ms: 2000 }));
  assert.equal(workspace.panesOf().length, 2);
  const surfPane = workspace.panesOf().find((pane) => pane.surface != null)!;
  assert.equal(surfPane.surface, "diff-demo");

  workspace.showSurface("s1", "walkthrough");
  assert.equal(workspace.panesOf().length, 2);
  assert.equal(surfPane.surface, "walkthrough");
  assert.equal(workspace.focused?.id, surfPane.id);

  workspace.close(surfPane.id);
  assert.equal(workspace.panesOf().length, 1);
  workspace.showSurface("s1", "diff-demo");
  assert.equal(workspace.panesOf().length, 2);
  assert.equal(workspace.focused?.surface, "diff-demo");
});

test("extractSurfaceParts splits application/json data from HTML/SVG surfaces without hiding standalone JSON", () => {
  const live = extractSurfaceParts([
    { title: "Dash", bundle: { "text/html": "<div id='app'></div>", "text/plain": "Dash" } },
    { bundle: { "application/json": '{"count":3,"items":["a","b"]}' } },
  ]);
  assert.equal(live.parts.length, 1);
  assert.ok(live.parts[0].view && "frame" in live.parts[0].view);
  assert.equal(live.hasData, true);
  assert.deepEqual(live.data, { count: 3, items: ["a", "b"] });

  const withNull = extractSurfaceParts([
    { bundle: { "image/svg+xml": "<svg/>" } },
    { bundle: { "application/json": "null" } },
  ]);
  assert.equal(withNull.parts.length, 1);
  assert.equal(withNull.hasData, true);
  assert.equal(withNull.data, null);

  const withRawObject = extractSurfaceParts([
    { bundle: { "text/html": "<div/>" } },
    { bundle: { "application/json": { ok: true } } },
  ]);
  assert.equal(withRawObject.parts.length, 1);
  assert.equal(withRawObject.hasData, true);
  assert.deepEqual(withRawObject.data, { ok: true });

  const invalidJson = extractSurfaceParts([
    { bundle: { "text/html": "<div/>" } },
    { bundle: { "application/json": "{not-json" } },
  ]);
  assert.equal(invalidJson.parts.length, 1);
  assert.equal(invalidJson.hasData, false);

  const standaloneJson = extractSurfaceParts([
    { title: "config.json", bundle: { "application/json": '{"a":1}' } },
  ]);
  assert.equal(standaloneJson.parts.length, 1);
  assert.equal(standaloneJson.hasData, false);
  assert.ok(standaloneJson.parts[0].view && !("frame" in standaloneJson.parts[0].view));
});
