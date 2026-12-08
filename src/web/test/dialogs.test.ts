import assert from "node:assert/strict";
import { test } from "node:test";
import { dialogsForPane, type DialogPane } from "../src/dialog/scope.ts";
import type { Dialog } from "../src/protocol.ts";

function dialog(id: number, agent: string): Dialog {
  return { id, agent, questions: [] };
}

function makePane(id: number, root: string, agent: string, dialogs: Dialog[]): DialogPane {
  return { id, agent, connection: { root, dialogs } };
}

test("dialogsForPane isolates dialogs to their owning session", () => {
  const connA = { root: "sA", dialogs: [] as Dialog[] };
  const connB = { root: "sB", dialogs: [dialog(1, "sB")] };
  const paneA: DialogPane = { id: 1, agent: "sA", connection: connA };
  const paneB: DialogPane = { id: 2, agent: "sB", connection: connB };

  assert.deepEqual(dialogsForPane(paneA, [paneA], 1), []);
  assert.deepEqual(dialogsForPane(paneA, [paneA, paneB], 1), []);
  assert.deepEqual(dialogsForPane(paneB, [paneA, paneB], 1).map((d) => d.id), [1]);
});

test("dialogsForPane routes a child agent dialog to its pane when visible, else falls back to the session pane", () => {
  const conn = { root: "s", dialogs: [dialog(1, "s/1"), dialog(2, "s")] };
  const rootPane: DialogPane = { id: 1, agent: "s", connection: conn };
  const childPane: DialogPane = { id: 2, agent: "s/1", connection: conn };

  assert.deepEqual(dialogsForPane(rootPane, [rootPane, childPane], 1).map((d) => d.id), [2]);
  assert.deepEqual(dialogsForPane(childPane, [rootPane, childPane], 1).map((d) => d.id), [1]);

  // When only the root pane is visible in this tab, child dialogs still appear there.
  assert.deepEqual(dialogsForPane(rootPane, [rootPane], 1).map((d) => d.id), [1, 2]);
});

test("dialogsForPane does not duplicate a dialog across two panes on the same agent", () => {
  const conn = { root: "s", dialogs: [dialog(1, "s"), dialog(2, "")] };
  const first: DialogPane = { id: 1, agent: "s", connection: conn };
  const second: DialogPane = { id: 2, agent: "s", connection: conn };

  assert.deepEqual(dialogsForPane(first, [first, second], 2), []);
  assert.deepEqual(dialogsForPane(second, [first, second], 2).map((d) => d.id), [1, 2]);

  // When neither matching pane is focused, the first matching pane claims it.
  const other = makePane(3, "other", "other", []);
  assert.deepEqual(dialogsForPane(first, [first, second, other], 3).map((d) => d.id), [1, 2]);
  assert.deepEqual(dialogsForPane(second, [first, second, other], 3), []);
});
