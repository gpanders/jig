import assert from "node:assert/strict";
import { beforeEach, test } from "node:test";
import { Connection } from "../src/connection.svelte.ts";
import type { PaneHost } from "../src/connection.svelte.ts";
import { Workspace } from "../src/workspace.svelte.ts";

function setup(kept?: Pick<Storage, "getItem" | "setItem">) {
  const opened: string[] = [];
  const closed: string[] = [];
  const workspace = new Workspace({
    open(id: string, host: PaneHost) {
      opened.push(id);
      const connection = new Connection(() => 0, host);
      connection.connecting = id;
      return connection;
    },
    close(connection: Connection) {
      closed.push(connection.root);
    },
  }, kept);
  return { workspace, opened, closed };
}

function texts(workspace: Workspace, index: number) {
  return workspace.panesOf()[index].feed.transcript.items.map((item) => ("text" in item ? item.text : item.kind));
}

beforeEach(() => sessionStorage.removeItem("jig.web.layout"));

test("panes on two sessions get their own connections and transcripts", () => {
  const { workspace, opened } = setup();
  workspace.start("a");
  workspace.split("row", "b/1");
  assert.deepEqual(opened, ["a", "b"]);
  const [first, second] = workspace.panesOf();
  first.connection.handle({ method: "user_message", params: { text: "in a", time: 1 }, agent: "a" });
  second.connection.handle({ method: "user_message", params: { text: "in b", time: 1 }, agent: "b/1" });
  assert.deepEqual(texts(workspace, 0), ["in a"]);
  assert.deepEqual(texts(workspace, 1), ["in b"]);
});

test("panes on one session share its connection", () => {
  const { workspace, opened } = setup();
  workspace.start("a");
  workspace.split("row", "a/2");
  workspace.newTab("a");
  assert.deepEqual(opened, ["a"]);
});

test("closing the last pane on a session closes its connection", () => {
  const { workspace, closed } = setup();
  workspace.start("a");
  workspace.split("row", "b");
  workspace.split("column", "b/1");
  workspace.close();
  assert.deepEqual(closed, []);
  workspace.close();
  assert.deepEqual(closed, ["b"]);
  assert.deepEqual([...workspace.connections.keys()], ["a"]);
});

test("showing another session's agent moves the pane to that session's connection", () => {
  const { workspace, opened, closed } = setup();
  workspace.start("a");
  const pane = workspace.focused!;
  workspace.show(pane, "b/3");
  assert.equal(pane.connection.root, "b");
  assert.equal(pane.agent, "b/3");
  assert.deepEqual(opened, ["a", "b"]);
  assert.deepEqual(closed, ["a"]);
});

test("a restored layout reopens the sessions of its panes", () => {
  const first = setup();
  assert.equal(first.workspace.start("a"), false);
  first.workspace.split("row", "b/1");
  first.workspace.save();
  const second = setup();
  assert.equal(second.workspace.start(""), true);
  assert.deepEqual(second.opened, ["a", "b"]);
  assert.deepEqual(second.workspace.panesOf().map((pane) => pane.agent), ["a", "b/1"]);
});

test("a reload restores the draft of each pane", () => {
  const first = setup();
  first.workspace.start("a");
  first.workspace.split("row", "b");
  first.workspace.panesOf()[0].prompt = "draft for a";
  first.workspace.panesOf()[1].prompt = "draft for b";
  first.workspace.save();
  const second = setup();
  second.workspace.start("");
  assert.deepEqual(second.workspace.panesOf().map((pane) => pane.prompt), ["draft for a", "draft for b"]);
});

test("an installed app reopens its last layout in a new window, whatever agent its URL names", () => {
  const values = new Map<string, string>();
  const kept = {
    getItem: (key: string) => values.get(key) ?? null,
    setItem: (key: string, value: string) => void values.set(key, value),
  };
  const first = setup(kept);
  first.workspace.start("a");
  first.workspace.split("row", "b");
  first.workspace.save();
  sessionStorage.removeItem("jig.web.layout");
  const second = setup(kept);
  assert.equal(second.workspace.start("c"), true);
  assert.deepEqual(second.workspace.panesOf().map((pane) => pane.agent), ["a", "b"]);
});

test("restore skips saved layouts with empty agents and split targets an explicit pane", () => {
  sessionStorage.setItem(
    "jig.web.layout",
    JSON.stringify({ layout: { tabs: [{ root: { pane: 1 }, focused: 1, zoomed: false }], current: 0 }, agents: { 1: "" } }),
  );
  const { workspace } = setup();
  assert.equal(workspace.start("a"), false);
  const left = workspace.focused!;
  workspace.split("row", "b");
  // Focus is now on the right pane; splitting `left` explicitly inserts beside `left`.
  workspace.split("column", "c", left.id);
  assert.deepEqual(workspace.panesOf().map((pane) => pane.agent), ["a", "c", "b"]);
});

test("workspace moves tabs and reports visible transcript sessions in the active tab", () => {
  const { workspace } = setup();
  workspace.start("a");
  workspace.split("row", "b/1");
  workspace.newTab("c");
  workspace.newSurfaceTab("d", "surf");

  assert.deepEqual([...workspace.visibleSessions()], []);
  workspace.selectTab(0);
  assert.deepEqual([...workspace.visibleSessions()].sort(), ["a", "b"]);

  workspace.moveTab(0, 2);
  assert.equal(workspace.layout.current, 2);
  assert.deepEqual(workspace.panesOf(2).map((pane) => pane.agent), ["a", "b/1"]);

  // focusAgent targets an exact agent (root or child); focusSession falls back to any pane of that session.
  assert.equal(workspace.focusAgent("b/1"), true);
  assert.equal(workspace.layout.current, 2);
  assert.equal(workspace.focused?.agent, "b/1");
  assert.equal(workspace.focusAgent("b/9"), false);
  assert.equal(workspace.focusSession("d"), false);
  assert.equal(workspace.focusSession("c"), true);
  assert.equal(workspace.layout.current, 0);
  assert.equal(workspace.focused?.agent, "c");
  assert.equal(workspace.focusSession("b"), true);
  assert.equal(workspace.layout.current, 2);
  assert.equal(workspace.focused?.agent, "b/1");
});

test("reload persists drafts with annotations and restores legacy plain drafts literally", () => {
  const first = setup();
  first.workspace.start("a");
  const pane = first.workspace.panesOf()[0];
  pane.prompt = "check @my file.txt";
  pane.annotations = [
    { range: { start: 6, end: 18 }, provider: "file", value: "my file.txt", available: true },
  ];
  first.workspace.save();

  const second = setup();
  second.workspace.start("");
  const restored = second.workspace.panesOf()[0];
  assert.equal(restored.prompt, "check @my file.txt");
  assert.deepEqual(restored.annotations, [
    { range: { start: 6, end: 18 }, provider: "file", value: "my file.txt", available: true },
  ]);

  sessionStorage.setItem(
    "jig.web.layout",
    JSON.stringify({
      layout: { tabs: [{ root: { pane: 1 }, focused: 1, zoomed: false }], current: 0 },
      agents: { 1: "a" },
      prompts: { 1: "@literal.txt #task" },
    }),
  );
  const legacy = setup();
  legacy.workspace.start("");
  const legacyPane = legacy.workspace.panesOf()[0];
  assert.equal(legacyPane.prompt, "@literal.txt #task");
  assert.deepEqual(legacyPane.annotations, []);
});

test("switching sessions retains each session's draft across switches, close, and reload", () => {
  const first = setup();
  first.workspace.start("a");
  const pane = first.workspace.focused!;
  pane.prompt = "draft for a @x.ts";
  pane.annotations = [
    { range: { start: 12, end: 17 }, provider: "file", value: "x.ts", available: true },
  ];

  first.workspace.show(pane, "b");
  assert.equal(pane.prompt, "");
  assert.deepEqual(pane.annotations, []);
  pane.prompt = "draft for b";

  first.workspace.show(pane, "a");
  assert.equal(pane.prompt, "draft for a @x.ts");
  assert.equal(pane.annotations.length, 1);
  first.workspace.save();

  const second = setup();
  second.workspace.start("");
  const restored = second.workspace.focused!;
  assert.equal(restored.agent, "a");
  assert.equal(restored.prompt, "draft for a @x.ts");
  assert.equal(restored.annotations.length, 1);

  second.workspace.show(restored, "b");
  assert.equal(restored.prompt, "draft for b");

  // Splitting the same session does not duplicate the live draft.
  second.workspace.split("row", "b");
  const [left, right] = second.workspace.panesOf();
  assert.equal(left.prompt, "draft for b");
  assert.equal(right.prompt, "");

  // Closing the pane with the draft stashes it; closing an empty sibling keeps it.
  second.workspace.close(left.id);
  second.workspace.newTab("a");
  second.workspace.close(right.id);
  second.workspace.newTab("b");
  assert.equal(second.workspace.focused?.prompt, "draft for b");
});
