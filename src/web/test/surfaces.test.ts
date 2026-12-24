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
const { bundleView } = await import("../src/render.ts");
const { Workspace } = await import("../src/workspace.svelte.ts");
import type { Surface } from "$protocol";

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

function surfaceMsg(overrides: Partial<Surface> & { id: string }): { method: "surface_updated"; params: Surface } {
  return {
    method: "surface_updated",
    params: {
      id: overrides.id,
      agent: overrides.agent ?? "s1",
      title: overrides.title ?? overrides.id,
      parts: overrides.parts ?? [{ title: overrides.title ?? overrides.id, bundle: { "text/plain": "body" } }],
      actions: overrides.actions ?? [],
      version: overrides.version ?? 1,
      updated_ms: overrides.updated_ms ?? 1000,
      open: overrides.open ?? false,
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

test("bundleView renders text/markdown as formatted markdown unless backed by a file", () => {
  const htmlPart = bundleView(
    {
      "text/html": "<div>Interactive</div>",
      "text/markdown": "# TUI fallback",
      "text/plain": "One-line caption",
    },
    true,
  );
  assert.deepEqual(htmlPart, {
    frame: "<div>Interactive</div>",
    caption: "One-line caption",
    kind: "html",
  });

  const svgPart = bundleView(
    {
      "image/svg+xml": "<svg/>",
      "text/markdown": "# TUI fallback",
      "text/plain": "SVG caption",
    },
    true,
  );
  assert.deepEqual(svgPart, { frame: "<svg/>", caption: "SVG caption", kind: "svg" });

  const diffPart = bundleView(
    {
      "text/x-diff": "@@ -1,1 +1,1 @@\n-old\n+new\n",
      "text/markdown": "# Notes",
    },
    true,
  );
  assert.ok(diffPart && "html" in diffPart);

  const mdTool = bundleView({ "text/markdown": "# Notes", "text/plain": "Notes" }, false);
  assert.deepEqual(mdTool, { markdown: "# Notes" });

  const mdSurface = bundleView({ "text/markdown": "# Notes", "text/plain": "Notes" }, true);
  assert.deepEqual(mdSurface, { markdown: "# Notes" });

  const mdFile = bundleView({ "text/markdown": "# README\n" }, false, { path: "/r/README.md", start: 1 });
  assert.ok(mdFile && "html" in mdFile);
  assert.match(mdFile.html, /# README/);
});

test("surface_updated updates quietly unless open is true, preserves focus, reuses surface pane, and re-opens when requested", () => {
  const workspace = makeWorkspace();
  workspace.start("s1");
  const agentPane = workspace.focused!;
  const conn = workspace.connection("s1");

  conn.handle(surfaceMsg({ id: "quiet", title: "Quiet", version: 1 }));
  assert.equal(workspace.panesOf().length, 1);
  assert.equal(conn.surfaces.get("quiet")?.title, "Quiet");

  conn.handle(surfaceMsg({ id: "walkthrough", title: "Loop.zig", version: 1, open: true }));
  assert.equal(workspace.panesOf().length, 2);
  assert.equal(workspace.focused, agentPane);
  const surfacePane = workspace.panesOf().find((pane) => pane.surface === "walkthrough");
  assert.ok(surfacePane);
  assert.equal(surfacePane.feed, null);

  conn.handle(surfaceMsg({ id: "walkthrough", title: "core.zig", version: 2 }));
  assert.equal(workspace.panesOf().length, 2);
  assert.equal(conn.surfaces.get("walkthrough")?.version, 2);

  conn.handle(surfaceMsg({ id: "diagram", title: "Architecture", version: 1, open: true }));
  assert.equal(workspace.panesOf().length, 2);
  assert.equal(surfacePane.surface, "diagram");

  conn.handle(surfaceMsg({ id: "walkthrough", title: "core.zig v3", version: 3 }));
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
  conn.handle(surfaceMsg({ id: "walkthrough", title: "core.zig v4", version: 4 }));
  assert.equal(workspace.panesOf().length, 1);

  conn.handle(surfaceMsg({ id: "diagram", title: "Architecture v3", version: 3, open: true }));
  assert.equal(workspace.panesOf().length, 2);
  assert.equal(workspace.focused, agentPane);
  const reopenedPane = workspace.panesOf().find((pane) => pane.surface === "diagram");
  assert.ok(reopenedPane);

  workspace.close(reopenedPane.id);
  assert.equal(workspace.panesOf().length, 1);

  conn.handle(surfaceMsg({ id: "existing-board", title: "Board", version: 5 }));
  assert.equal(workspace.panesOf().length, 1);
  assert.equal(conn.surfaces.get("existing-board")?.version, 5);

  workspace.openSurface("s1", "diagram");
  assert.equal(workspace.panesOf().length, 2);
  assert.equal(workspace.focused?.surface, "diagram");
  const manualPane = workspace.focused!;
  workspace.show(manualPane, "s1");
  assert.equal(manualPane.surface, null);
  conn.handle(surfaceMsg({ id: "diagram", title: "Architecture v4", version: 4 }));
  assert.equal(workspace.panesOf().length, 2);
  assert.equal(manualPane.surface, null);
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

  conn.handle(surfaceMsg({ id: "walkthrough", title: "Loop.zig", version: 1, updated_ms: 1000, open: true }));
  conn.handle(surfaceMsg({ id: "diff-demo", title: "Diff", version: 1, updated_ms: 2000, open: true }));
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

test("surface_removed removes surface, closes panes, and returns last pane to root agent", () => {
  const workspace = makeWorkspace();
  workspace.start("s1");
  const agentPane = workspace.focused!;
  const conn = workspace.connection("s1");

  conn.handle(surfaceMsg({ id: "dash", title: "Dashboard", version: 1, open: true }));
  assert.equal(conn.surfaces.size, 1);
  assert.equal(workspace.panesOf().length, 2);

  conn.handle({ method: "surface_removed", params: "dash" });
  assert.equal(conn.surfaces.size, 0);
  assert.equal(workspace.panesOf().length, 1);
  assert.equal(workspace.focused, agentPane);

  conn.handle(surfaceMsg({ id: "solo", title: "Solo", version: 1, open: true }));
  const soloPane = workspace.panesOf().find((pane) => pane.surface === "solo")!;
  workspace.close(agentPane.id);
  assert.equal(workspace.panes.size, 1);
  assert.equal(workspace.focused, soloPane);

  conn.handle({ method: "surface_removed", params: "solo" });
  assert.equal(conn.surfaces.size, 0);
  assert.equal(workspace.panes.size, 1);
  assert.equal(soloPane.surface, null);
  assert.equal(soloPane.agent, "s1");
});

test("Connection.setSurfaceView aggregates panes, deduplicates, and replays on attach and resync", () => {
  const workspace = makeWorkspace();
  const sent: Array<{ method: string; params: unknown }> = [];
  const conn = workspace.connection("s1");
  const origRequest = conn.request.bind(conn);
  conn.request = ((method: string, params: unknown, onDone?: unknown) => {
    sent.push({ method, params });
    return origRequest(method as never, params as never, onDone as never);
  }) as typeof conn.request;

  // Before attach, views queue locally and flush once attached.
  conn.setSurfaceView(1, "nvim", { width: 640, height: 480, cols: 80, rows: 30 });
  assert.equal(sent.length, 0);

  conn.attached({
    options: {},
    snapshot: {
      session: { id: "s1", model: "fake/mock", cwd: "/work", models: [] },
      agents: [],
      jobs: [],
      dialogs: [],
      surfaces: [surfaceMsg({ id: "nvim", title: "Neovim", version: 1 }).params],
    },
  } as never);
  const viewCalls = () => sent.filter((entry) => entry.method === "surface_view");
  assert.equal(viewCalls().length, 1);
  assert.deepEqual(viewCalls()[0].params, {
    surface: "nvim",
    views: [{ width: 640, height: 480, cols: 80, rows: 30 }],
  });

  // Identical update is deduplicated.
  conn.setSurfaceView(1, "nvim", { width: 640, height: 480, cols: 80, rows: 30 });
  assert.equal(viewCalls().length, 1);

  // Second pane aggregates both views.
  conn.setSurfaceView(2, "nvim", { width: 400, height: 300 });
  assert.equal(viewCalls().length, 2);
  assert.deepEqual(viewCalls()[1].params, {
    surface: "nvim",
    views: [
      { width: 640, height: 480, cols: 80, rows: 30 },
      { width: 400, height: 300 },
    ],
  });

  // Resync re-sends current views.
  conn.handle({ method: "resync" } as never);
  assert.equal(viewCalls().length, 3);

  // Closing both panes sends an empty list once.
  conn.setSurfaceView(1, "nvim", null);
  conn.setSurfaceView(2, "nvim", null);
  assert.equal(viewCalls().length, 5);
  assert.deepEqual(viewCalls()[4].params, { surface: "nvim", views: [] });
});
