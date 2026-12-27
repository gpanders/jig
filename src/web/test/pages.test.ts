import assert from "node:assert/strict";
import { test } from "node:test";
import { Transcript, type EntryRange, type Item, type TranscriptMessage } from "../src/transcript/model.svelte.ts";
import { app } from "../src/state.svelte.ts";

app.set("tools", "coalesced");
const empty = { text: "", runs: [] };

function setup() {
  const requests: EntryRange[] = [];
  let fail = () => {};
  const transcript = new Transcript({
    running: () => false,
    fetch: (range, failed) => {
      requests.push(range);
      fail = failed;
    },
  });
  return { transcript, requests, fail: () => fail() };
}

function prompt(id: number, text = `prompt ${id}`): TranscriptMessage {
  return { method: "user_message", params: { id, text, time: 1000 + id, images: [], queue_ref: null, queued: false } };
}

function page(transcript: Transcript, from: number, to: number, last: number, messages?: TranscriptMessage[]) {
  const params = { from, to, last };
  transcript.handle({ method: "replay_started", params });
  const entries = messages ?? Array.from({ length: to - from + 1 }, (_, index) => prompt(from + index));
  for (const message of entries) transcript.handle(message);
  transcript.handle({ method: "replay_ended", params });
}

const shape = (transcript: Transcript) => transcript.items.map((item: Item) =>
  item.kind === "gap" ? `gap ${item.from}-${item.to}` : item.kind === "user" ? item.text : item.kind);

test("a page fills the part of a gap that it covers", () => {
  const { transcript, requests } = setup();
  page(transcript, 98, 99, 99);
  assert.deepEqual(shape(transcript), ["gap 0-97", "prompt 98", "prompt 99"]);

  transcript.load({ from: 40, to: 97 });
  transcript.load({ to: 97 });
  assert.deepEqual(requests, [{ from: 40, to: 97 }]);
  page(transcript, 40, 41, 99);
  assert.deepEqual(shape(transcript), ["gap 0-39", "prompt 40", "prompt 41", "gap 42-97", "prompt 98", "prompt 99"]);
  transcript.dispose();
});

test("an empty page removes the requested part of a gap", () => {
  const { transcript } = setup();
  page(transcript, 5, 5, 5);
  transcript.load({ to: 4 });
  const params = { from: null, to: null, last: 5 };
  transcript.handle({ method: "replay_started", params });
  transcript.handle({ method: "replay_ended", params });
  assert.deepEqual(shape(transcript), ["prompt 5"]);
  transcript.dispose();
});

test("a gap that the core cannot send is not requested again until the transcript refreshes", () => {
  const { transcript, requests, fail } = setup();
  page(transcript, 5, 5, 5);
  transcript.load({ to: 4 });
  fail();
  const gap = transcript.items[0];
  assert.ok(gap.kind === "gap" && gap.failed);
  transcript.load({ to: 4 });
  assert.equal(requests.length, 1);

  page(transcript, 5, 5, 5);
  assert.ok(transcript.items[0].kind === "gap" && !transcript.items[0].failed);
  transcript.dispose();
});

test("a refresh leaves a gap for the entries that it missed and keeps the items that it repeats", () => {
  const { transcript } = setup();
  page(transcript, 0, 3, 3);
  const before = [...transcript.items];
  page(transcript, 2, 3, 3);
  assert.deepEqual([...transcript.items], before);

  page(transcript, 8, 9, 9);
  assert.deepEqual(shape(transcript), ["prompt 0", "prompt 1", "prompt 2", "prompt 3", "gap 4-7", "prompt 8", "prompt 9"]);
  transcript.dispose();
});

test("the parts of a streamed reply get its id when it finishes", () => {
  const { transcript } = setup();
  transcript.handle({ method: "reply_started", params: { time: 1 } });
  transcript.handle({ method: "thinking_delta", params: "hmm" });
  transcript.handle({ method: "text_delta", params: "done" });
  transcript.handle({ method: "tool_call", params: { id: null, call_id: "c", parent: null, name: "bash", icon: null, summary: empty, body: [], streaming: false } });
  assert.deepEqual(transcript.items.map((item) => item.kind !== "group" && item.kind !== "gap" && item.id), [null, null, null]);
  transcript.handle({ method: "reply_finished", params: { id: 7 } });
  assert.deepEqual(transcript.items.map((item) => item.kind !== "group" && item.kind !== "gap" && item.id), [7, 7, 7]);
  transcript.dispose();
});

test("the entries that showed least recently unload, and come back as the user left them", () => {
  const { transcript, requests } = setup();
  const post = (id: number): TranscriptMessage => ({
    method: "post",
    params: { id, queue_ref: null, queued: false, name: "note", text: "head\nbody", origin: "extension", from_agent: "", time: id },
  });
  const entry = (id: number) => (id === 300 ? post(id) : prompt(id));
  page(transcript, 0, 999, 999, Array.from({ length: 1000 }, (_, id) => entry(id)));
  const opened = transcript.items[300];
  assert.ok(opened.kind === "post");
  opened.open = true;
  transcript.see(transcript.items.slice(256, 384));
  transcript.see(transcript.items.slice(0, 256));
  transcript.see(transcript.items.slice(384));

  const size = transcript.size();
  transcript.unload(size - 1, new Set(), (items) => items.length * 10);
  const gap = transcript.items[256];
  assert.ok(gap.kind === "gap");
  assert.deepEqual([gap.from, gap.to, gap.height], [256, 383, 1280]);
  assert.ok(transcript.size() < size);

  const kept = transcript.items.slice(0, 10);
  transcript.unload(0, new Set(kept), () => 10);
  assert.deepEqual(transcript.items.slice(0, 10), kept);
  assert.equal(shape(transcript).at(-1), "prompt 999");
  assert.ok(transcript.items.length < 300);

  transcript.load({ from: 300, to: 300 });
  assert.equal(requests.length, 1);
  page(transcript, 300, 300, 999, [post(300)]);
  const loaded = transcript.items.find((item) => item.kind === "post");
  assert.ok(loaded?.kind === "post" && loaded.open);
  transcript.dispose();
});

test("items without an id and running calls stay loaded", () => {
  const { transcript } = setup();
  transcript.handle({ method: "tool_call", params: { id: 0, call_id: "running", parent: null, name: "bash", icon: null, summary: empty, body: [], streaming: false } });
  transcript.handle({ method: "user_message", params: { id: null, text: "unsaved", time: 1, images: [], queue_ref: null, queued: false } });
  for (let id = 1; id < 600; id += 1) transcript.handle(prompt(id));
  transcript.unload(0, new Set(), () => 10);
  assert.equal(transcript.items[0].kind, "tool");
  assert.equal(shape(transcript)[1], "unsaved");
  assert.equal(transcript.items[2].kind, "gap");
  transcript.dispose();
});

test("gaps still load after a page that reaches the end of the transcript", () => {
  const { transcript, requests } = setup();
  page(transcript, 5, 5, 5);
  transcript.missing(6);
  transcript.load({ from: 6, to: 6 });
  page(transcript, 6, 6, 6);
  assert.deepEqual(shape(transcript), ["gap 0-4", "prompt 5", "prompt 6"]);
  transcript.load({ to: 4 });
  assert.equal(requests.length, 2);
  transcript.dispose();
});

test("a page that arrives after a refresh fills its gap", () => {
  const { transcript } = setup();
  page(transcript, 98, 99, 99);
  transcript.load({ to: 97 });
  page(transcript, 97, 99, 99);
  page(transcript, 96, 97, 99);
  assert.deepEqual(shape(transcript), ["gap 0-95", "prompt 96", "prompt 97", "prompt 98", "prompt 99"]);
  transcript.dispose();
});

const call = (id: number): TranscriptMessage => ({
  method: "tool_call",
  params: { id, call_id: "c", parent: null, name: "bash", icon: null, summary: empty, body: [], streaming: false },
});
const result = (id: number): TranscriptMessage => ({
  method: "tool_result",
  params: { id, call_id: "c", is_error: false, summary: empty, body: [], time: 0, elapsed_ms: null },
});

test("a missed result reaches its loaded call when the gap after the call loads", () => {
  const { transcript } = setup();
  page(transcript, 0, 0, 0);
  transcript.handle(call(1));
  page(transcript, 4, 5, 5);
  assert.deepEqual(shape(transcript), ["prompt 0", "tool", "gap 2-3", "prompt 4", "prompt 5"]);
  transcript.load({ from: 2, to: 3 });
  page(transcript, 0, 3, 5, [prompt(0), call(1), result(2), prompt(3)]);
  assert.deepEqual(shape(transcript), ["prompt 0", "tool", "prompt 3", "prompt 4", "prompt 5"]);
  const tool = transcript.items[1];
  assert.ok(tool.kind === "tool" && tool.resultId === 2);
  transcript.dispose();
});

test("a call stays loaded when its result is one of the latest entries", () => {
  const { transcript } = setup();
  transcript.handle(call(0));
  transcript.handle(result(700));
  for (let id = 701; id < 710; id += 1) transcript.handle(prompt(id));
  transcript.unload(0, new Set(), () => 10);
  assert.equal(transcript.items[0].kind, "tool");
  transcript.dispose();
});
