import assert from "node:assert/strict";
import { test } from "node:test";
import {
  applyTextEdit,
  countPasteLines,
  expandAtomicDeletion,
  normalizePaste,
  pasteMarkerLabel,
  utf16ToUtf8,
  utf8ToUtf16,
  type EditorMarker,
} from "../src/footer/paste.ts";

test("paste normalization and strict 10-line / 1000-byte thresholds match the TUI", () => {
  assert.equal(normalizePaste("a\r\nb\rc\td"), "a\nb\nc    d");
  assert.equal(countPasteLines(""), 0);
  assert.equal(countPasteLines("1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n"), 10);
  assert.equal(countPasteLines("1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11"), 11);
  assert.equal(pasteMarkerLabel(1, "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n"), null);
  assert.equal(pasteMarkerLabel(1, "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11"), "[paste #1 +11 lines]");

  const exactBytes = "é".repeat(500);
  assert.equal(pasteMarkerLabel(1, exactBytes), null);
  assert.equal(pasteMarkerLabel(1, `${exactBytes}x`), "[paste #1 1001 chars]");
});

test("UTF-16 and UTF-8 offsets convert cleanly around emoji and combining marks", () => {
  const text = "😀e\u0301 @x";
  assert.equal(utf16ToUtf8(text, 2), 4);
  assert.equal(utf16ToUtf8(text, 4), 7);
  assert.equal(utf16ToUtf8(text, 5), 8);
  assert.equal(utf8ToUtf16(text, 4), 2);
  assert.equal(utf8ToUtf16(text, 7), 4);
  assert.equal(utf8ToUtf16(text, 8), 5);
  assert.equal(utf8ToUtf16(text, 10), 7);
});

test("applyTextEdit shifts, keeps, and drops atomic markers correctly", () => {
  const markers: EditorMarker[] = [
    { id: 1, range: { start: 3, end: 23 }, kind: "paste", content: "big @foo" },
  ];
  const prev = "é [paste #1 +11 lines] tail";
  const insertedBefore = "aé [paste #1 +11 lines] tail";
  assert.deepEqual(applyTextEdit(prev, insertedBefore, markers), [
    { id: 1, range: { start: 4, end: 24 }, kind: "paste", content: "big @foo" },
  ]);

  const insertedAfter = "é [paste #1 +11 lines] tail!";
  assert.deepEqual(applyTextEdit(prev, insertedAfter, markers), markers);

  const editedInside = "é [paste #1 +1 lines] tail";
  assert.deepEqual(applyTextEdit(prev, editedInside, markers), []);

  const del = expandAtomicDeletion(prev, markers, 20, 21);
  assert.deepEqual(del, { start: 2, end: 22, removed: true });
});

test("pane preserves paste and image markers across failed send, recall, and new drafts", async () => {
  const { Pane } = await import("../src/pane.svelte.ts");
  const { Connection } = await import("../src/connection.svelte.ts");
  const sent: Array<{ method: string; params: Record<string, unknown> }> = [];
  const dones: Array<((result: unknown, error?: { code: string; message?: string }) => void) | undefined> = [];
  const panes: InstanceType<typeof Pane>[] = [];
  const connection = new Connection(
    (method: string, params?: unknown, done?: (r: unknown, e?: { code: string; message?: string }) => void) => {
      sent.push({ method, params: params as Record<string, unknown> });
      dones.push(done);
      return 0;
    },
    { panes: () => panes, focused: () => panes[0] },
  );
  connection.connecting = "s";
  const pane = new Pane(connection, "s");
  panes.push(pane);
  const big = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11 @foo";
  pane.setPrompt("[image #1 png 1 KB] ");
  pane.insertPaste(big, pane.prompt.length, pane.prompt.length);
  await pane.submit(false);
  const submitted = sent.at(-1)!;
  assert.equal(submitted.method, "prompt_send");
  assert.equal(submitted.params.text, "[image #1 png 1 KB] [paste #1 +11 lines]");
  assert.deepEqual(submitted.params.attachments, [
    { range: { start: 20, end: 40 }, kind: { paste: big } },
  ]);

  pane.setPrompt("newer ");
  const img = { media_type: "image/png", data: "aGk=" };
  pane.restore("recalled ", [{ range: { start: 0, end: 8 }, kind: { image: img } }]);
  assert.equal(pane.prompt, "recalled \n\nnewer ");
  assert.equal(pane.markers.length, 1);
  assert.deepEqual(pane.markers[0].range, { start: 0, end: 8 });

  dones.at(-1)?.(null, { code: "busy", message: "try again" });
  assert.equal(pane.prompt, "[image #1 png 1 KB] [paste #1 +11 lines]\n\nrecalled \n\nnewer ");
  assert.equal(pane.markers.length, 2);
  assert.deepEqual(pane.markers[0].range, { start: 20, end: 40 });
  assert.deepEqual(pane.markers[1].range, { start: 42, end: 50 });
});

test("accepting the same value twice keeps one reference and pasting replaces it", async () => {
  const { Pane } = await import("../src/pane.svelte.ts");
  const { Connection } = await import("../src/connection.svelte.ts");
  const conn = new Connection(() => 0, { panes: () => [], focused: () => null });
  conn.connecting = "s";
  conn.attachmentProviders = [{ name: "task", prefix: "~", description: "", icon: null, can_complete: false, can_resolve: true }];
  const pane = new Pane(conn, "s");
  pane.setPrompt("~abc");
  for (let i = 0; i < 2; i++) {
    pane.syncCompletion(4);
    assert.ok(pane.acceptCompletion());
    assert.equal(pane.annotations.length, 1);
  }
  pane.insertPaste("~abc", 0, 4);
  assert.equal(pane.annotations.length, 0);
  pane.setPrompt("~");
  pane.syncCompletion(1);
  assert.equal(pane.acceptCompletion(), null);
});
